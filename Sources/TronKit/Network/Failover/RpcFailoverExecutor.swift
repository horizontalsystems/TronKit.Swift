import Alamofire
import Foundation

/// One request to a node, independent of the node it is sent to.
struct NodeRequest {
    /// Health is tracked per style: java-tron serves the two APIs on different ports and JSON-RPC is off by default,
    /// so a node can serve one style and not the other.
    enum Style: Hashable {
        /// `POST jsonrpc`
        case jsonRpc
        /// `wallet/*`
        case fullNode
    }

    let style: Style
    /// Relative to the node URL, e.g. `jsonrpc` or `wallet/getaccount`.
    let path: String
    let method: HTTPMethod
    let parameters: [String: Any]
    /// False for a request the node may have acted on although its reply was lost (a broadcast).
    let isSafeToResend: Bool
    /// Where this request starts in each node's API keys: attempt `n` on a node uses key `(apiKeyOffset + n) % count`, so
    /// a retry on the same node goes out with another key whatever other requests do meanwhile.
    var apiKeyOffset = 0
}

protocol INodeTransport {
    /// `attempt` counts the earlier tries of this request on this node (0 for the first one).
    func send(node: RpcNode, request: NodeRequest, attempt: Int, timeout: TimeInterval?) async throws -> Any
}

/// Sends one request to the nodes of a provider, moving to the next node on a node fault.
struct RpcFailoverExecutor {
    static let multiNodeTimeout: TimeInterval = 15
    static let singleNodeAttempts = 3

    private let nodes: [RpcNode]
    private let transport: INodeTransport
    private let health: RpcNodeHealth

    init(nodes: [RpcNode], transport: INodeTransport, health: RpcNodeHealth = .shared) {
        self.nodes = nodes
        self.transport = transport
        self.health = health
    }

    /// `parse` turns a node's reply into the result; an error it throws is classified like a transport error.
    func execute<T>(request: NodeRequest, parse: (Any) throws -> T) async throws -> T {
        guard !nodes.isEmpty else {
            throw TronNodeProvider.RequestError.noNodes
        }

        let scope = request.style
        let order = health.ordered(nodes, scope: scope)
        let attempts = nodes.count == 1 ? Self.singleNodeAttempts : nodes.count
        // A single node keeps the network manager's own timeout; in a pool a hanging node must not hold the request for long.
        let timeout: TimeInterval? = nodes.count > 1 ? Self.multiNodeTimeout : nil
        var lastError: Error = TronNodeProvider.RequestError.noNodes
        // Unrecognised JSON-RPC errors not yet confirmed by another node, in the order they were returned.
        var unconfirmedErrors = [UnrecognizedError]()

        for attempt in 0 ..< attempts {
            let node = order[attempt % order.count]

            try Task.checkCancellation()

            do {
                let json = try await transport.send(node: node, request: request, attempt: attempt / order.count, timeout: timeout)
                let result = try parse(json)

                // Another node answered, so the nodes that returned an unrecognised error were wrong. An answer from a
                // user-added node is not trusted enough to blame a predefined node.
                for unconfirmed in unconfirmedErrors where unconfirmed.node.isUserAdded || !node.isUserAdded {
                    health.reportFailure(url: unconfirmed.node.url, rateLimited: false, scope: scope)
                }

                health.reportSuccess(url: node.url, scope: scope)
                return result
            } catch {
                // A cancelled task can surface as a broken response; it says nothing about the node.
                if Task.isCancelled {
                    throw CancellationError()
                }

                switch RpcErrorClassifier.classify(error, isSafeToResend: request.isSafeToResend) {
                case .cancelled, .deviceOffline:
                    throw error
                case .requestError:
                    // The request itself is at fault. The node's health is left as it is, so error replies cannot clear a cooldown.
                    throw error
                case .unsupported:
                    lastError = error
                case let .unrecognizedError(code, message):
                    let unrecognized = UnrecognizedError(node: node, error: error, code: code, message: message)

                    // The same reply from two nodes is a genuine answer to the request; nobody is penalised.
                    if let match = unconfirmedErrors.first(where: { $0.matches(unrecognized) }) {
                        throw match.error
                    }

                    // A single node cannot be checked against another one.
                    if nodes.count == 1 {
                        throw error
                    }

                    unconfirmedErrors.append(unrecognized)
                case let .nodeFault(kind):
                    health.reportFailure(url: node.url, rateLimited: kind == .rateLimited, scope: scope)

                    // The node may have processed a request that must not be repeated (e.g. a broadcast transaction).
                    if !request.isSafeToResend, kind == .ambiguous {
                        throw error
                    }

                    // Repeating at once to the only node that is limiting would only be limited again. With two or more
                    // API keys the next attempt of this request goes out with the next key after its own (see
                    // `NodeRequest.apiKeyOffset`); with one key or none the caller retries later.
                    if nodes.count == 1, kind == .rateLimited, Self.usableApiKeyCount(node) <= 1 {
                        throw error
                    }

                    lastError = error
                }
            }
        }

        // No other node confirmed or contradicted the unrecognised error, so it is thrown without blaming its node.
        if let first = unconfirmedErrors.first {
            throw first.error
        }

        throw lastError
    }

    private static func usableApiKeyCount(_ node: RpcNode) -> Int {
        node.apiKeys.filter { !$0.isEmpty }.count
    }
}

extension RpcFailoverExecutor {
    /// Only JSON-RPC errors are unrecognised; full-node errors are classified by their code.
    private struct UnrecognizedError {
        let node: RpcNode
        let error: Error
        let code: Int
        let message: String

        func matches(_ other: UnrecognizedError) -> Bool {
            code == other.code && Self.normalized(message) == Self.normalized(other.message)
        }

        /// Lowercased, with hex values and then digit runs replaced by placeholders and whitespace collapsed, so replies
        /// that differ only in an amount, address or hash still match.
        private static func normalized(_ message: String) -> String {
            message
                .lowercased()
                .replacingOccurrences(of: "0x[0-9a-f]+", with: "<hex>", options: .regularExpression)
                .replacingOccurrences(of: "[0-9]+", with: "<num>", options: .regularExpression)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
