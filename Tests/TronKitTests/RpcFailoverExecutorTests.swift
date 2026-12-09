import Foundation
@testable import HsToolKit
@testable import TronKit
import XCTest

final class RpcFailoverExecutorTests: XCTestCase {
    private let node1 = RpcNode(url: URL(string: "https://node1.example")!, auth: "secret1")
    private let node2 = RpcNode(url: URL(string: "https://node2.example")!, headers: ["X-API-Key": "key2"])
    private let node3 = RpcNode(url: URL(string: "https://node3.example")!, apiKeys: ["grid1", "grid2"])
    private let node4 = RpcNode(url: URL(string: "https://node4.example")!)
    private let userAdded = RpcNode(url: URL(string: "https://custom1.example")!, isUserAdded: true)
    private let userAdded2 = RpcNode(url: URL(string: "https://custom2.example")!, isUserAdded: true)
    private let oneKeyNode = RpcNode(url: URL(string: "https://one-key.example")!, apiKeys: ["key", ""])

    private let scope = NodeRequest.Style.jsonRpc
    private var health: RpcNodeHealth!

    override func setUp() {
        super.setUp()
        let now = Date()
        health = RpcNodeHealth(now: { now })
    }

    private func ordered(_ nodes: [RpcNode]) -> [RpcNode] {
        health.ordered(nodes, scope: scope)
    }

    /// `eth_blockNumber` through the executor, parsed as `TronNodeProvider` parses JSON-RPC replies.
    private func blockNumber(nodes: [RpcNode], transport: FakeTransport, isSafeToResend: Bool = true) async throws -> Int {
        let request = NodeRequest(style: .jsonRpc, path: "jsonrpc", method: .post, parameters: [:], isSafeToResend: isSafeToResend)
        let rpc = BlockNumberJsonRpc()

        return try await RpcFailoverExecutor(nodes: nodes, transport: transport, health: health).execute(request: request) { json in
            guard let rpcResponse = JsonRpcResponse.response(jsonObject: json) else {
                throw TronNodeProvider.RequestError.invalidResponse
            }

            return try rpc.parse(response: rpcResponse)
        }
    }

    func testFaultOnFirstNodeThenSuccessOnSecond() async throws {
        let transport = FakeTransport([
            node1.url: [.failure(URLError(.cannotConnectToHost))],
            node2.url: [.success(Self.result("0x10"))],
        ])

        let value = try await blockNumber(nodes: [node1, node2, node4], transport: transport)

        XCTAssertEqual(value, 16)
        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url, node2.url])
        XCTAssertEqual(ordered([node1, node2]), [node2, node1])
    }

    func testRequestErrorIsThrownWithoutTryingNextNode() async {
        let transport = FakeTransport([
            node1.url: [.success(Self.error(code: -32000, message: "execution reverted"))],
            node2.url: [.success(Self.result("0x10"))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1, node2], transport: transport)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(RpcErrorClassifier.classify(error), .requestError)
        }

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
    }

    func testRequestErrorDoesNotClearCooldown() async {
        // Both nodes cooling, node1 for less time, so it is tried first.
        health.reportFailure(url: node1.url, rateLimited: false, scope: scope)
        health.reportFailure(url: node2.url, rateLimited: true, scope: scope)

        let transport = FakeTransport([
            node1.url: [.success(Self.error(code: -32000, message: "execution reverted"))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1, node2], transport: transport)
            XCTFail("Expected an error")
        } catch {}

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
        XCTAssertEqual(ordered([node1, node4]), [node4, node1])
    }

    func testUnsupportedMethodMovesOnWithoutPenalty() async throws {
        let transport = FakeTransport([
            node1.url: [.success(Self.error(code: -32601, message: "method not found"))],
            node2.url: [.success(Self.result("0x10"))],
        ])

        let value = try await blockNumber(nodes: [node1, node2], transport: transport)

        XCTAssertEqual(value, 16)
        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url, node2.url])
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    // MARK: Unrecognised JSON-RPC errors

    func testUnrecognisedRpcErrorThenSuccessPenalisesFirstNode() async throws {
        let transport = FakeTransport([
            node1.url: [.success(Self.error(code: -32000, message: "made up error"))],
            node2.url: [.success(Self.result("0x10"))],
        ])

        let value = try await blockNumber(nodes: [node1, node2], transport: transport)

        XCTAssertEqual(value, 16)
        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url, node2.url])
        XCTAssertEqual(ordered([node1, node2]), [node2, node1])
    }

    func testSameUnrecognisedRpcErrorFromTwoNodesIsThrownWithoutPenalties() async {
        let transport = FakeTransport([
            node1.url: [.success(Self.error(code: -32000, message: "gas required exceeds allowance (0)"))],
            node2.url: [.success(Self.error(code: -32000, message: "  Gas required exceeds allowance (123) "))],
            node4.url: [.success(Self.result("0x10"))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1, node2, node4], transport: transport)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(rpcErrorMessage(error), "gas required exceeds allowance (0)")
        }

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url, node2.url])
        XCTAssertEqual(ordered([node1, node2, node4]), [node1, node2, node4])
    }

    func testUserAddedSuccessDoesNotPenalisePredefinedNode() async throws {
        let transport = FakeTransport([
            node1.url: [.success(Self.error(code: -32000, message: "made up error"))],
            userAdded.url: [.success(Self.result("0x10"))],
        ])

        let value = try await blockNumber(nodes: [node1, userAdded], transport: transport)

        XCTAssertEqual(value, 16)
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    func testPredefinedSuccessPenalisesUserAddedNode() async throws {
        let transport = FakeTransport([
            userAdded.url: [.success(Self.error(code: -32000, message: "made up error"))],
            node1.url: [.success(Self.result("0x10"))],
        ])

        let value = try await blockNumber(nodes: [userAdded, node1], transport: transport)

        XCTAssertEqual(value, 16)
        XCTAssertEqual(ordered([userAdded, node2]), [node2, userAdded])
    }

    func testUserAddedSuccessPenalisesUserAddedNode() async throws {
        let transport = FakeTransport([
            userAdded.url: [.success(Self.error(code: -32000, message: "made up error"))],
            userAdded2.url: [.success(Self.result("0x10"))],
        ])

        let value = try await blockNumber(nodes: [userAdded, userAdded2], transport: transport)

        XCTAssertEqual(value, 16)
        XCTAssertEqual(ordered([userAdded, node2]), [node2, userAdded])
    }

    func testSingleNodeIsTriedOnceOnUnrecognisedError() async {
        let transport = FakeTransport([
            node1.url: [.success(Self.error(code: -32000, message: "made up error"))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1], transport: transport)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(rpcErrorMessage(error), "made up error")
        }

        XCTAssertEqual(transport.calls.count, 1)
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    // MARK: Cancellation

    func testCancellationErrorStopsLoop() async {
        let transport = FakeTransport([
            node1.url: [.failure(CancellationError())],
            node2.url: [.success(Self.result("0x10"))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1, node2], transport: transport)
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    func testCancelledTaskWithBrokenResponseDoesNotPenaliseNode() async {
        let transport = FakeTransport([
            node1.url: [.failure(NetworkManager.ResponseError(statusCode: 200, json: nil, rawData: nil))],
            node2.url: [.success(Self.result("0x10"))],
        ])
        transport.cancelCurrentTaskOnSend = true

        do {
            _ = try await blockNumber(nodes: [node1, node2], transport: transport)
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    func testDeviceOfflineIsThrownWithoutPenalty() async {
        let transport = FakeTransport([
            node1.url: [.failure(URLError(.notConnectedToInternet))],
            node2.url: [.success(Self.result("0x10"))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1, node2], transport: transport)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    // MARK: Attempts and timeouts

    func testAllNodesFailThrowsLastErrorAfterOneAttemptPerNode() async {
        let transport = FakeTransport([
            node1.url: [.failure(URLError(.cannotConnectToHost))],
            node2.url: [.failure(URLError(.cannotFindHost))],
            node4.url: [.failure(URLError(.timedOut))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1, node2, node4], transport: transport)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url, node2.url, node4.url])
    }

    func testSingleNodeIsTriedThreeTimesOnFaults() async {
        let transport = FakeTransport([
            node1.url: [.failure(URLError(.timedOut))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1], transport: transport)
            XCTFail("Expected an error")
        } catch {}

        XCTAssertEqual(transport.calls.count, 3)
        XCTAssertEqual(transport.calls.map(\.attempt), [0, 1, 2])
        XCTAssertTrue(transport.calls.allSatisfy { $0.timeout == nil })
    }

    func testSingleNodeIsTriedOnceOnRequestError() async {
        let transport = FakeTransport([
            node1.url: [.success(Self.error(code: 3, message: "execution reverted"))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1], transport: transport)
            XCTFail("Expected an error")
        } catch {}

        XCTAssertEqual(transport.calls.count, 1)
    }

    func testSingleRateLimitedNodeWithOneKeyIsTriedOnce() async {
        let transport = FakeTransport([
            oneKeyNode.url: [.failure(NetworkManager.ResponseError(statusCode: 429, json: nil, rawData: nil))],
        ])

        do {
            _ = try await blockNumber(nodes: [oneKeyNode], transport: transport)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(RpcErrorClassifier.classify(error), .nodeFault(.rateLimited))
        }

        XCTAssertEqual(transport.calls.count, 1)
        XCTAssertEqual(ordered([oneKeyNode, node2]), [node2, oneKeyNode])
    }

    func testSingleRateLimitedNodeWithoutKeysIsTriedOnce() async {
        let transport = FakeTransport([
            node1.url: [.success(Self.error(code: 429, message: "Too Many Requests"))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1], transport: transport)
            XCTFail("Expected an error")
        } catch {}

        XCTAssertEqual(transport.calls.count, 1)
    }

    func testSingleRateLimitedNodeWithTwoKeysIsRetried() async throws {
        let transport = FakeTransport([
            node3.url: [.failure(NetworkManager.ResponseError(statusCode: 403, json: ["Error": "The key exceeds the frequency limit(15)"], rawData: nil)), .success(Self.result("0x10"))],
        ])

        let value = try await blockNumber(nodes: [node3], transport: transport)

        XCTAssertEqual(value, 16)
        XCTAssertEqual(transport.calls.count, 2)
    }

    func testMultiNodeUsesShortTimeout() async throws {
        let transport = FakeTransport([
            node1.url: [.success(Self.result("0x1"))],
        ])

        _ = try await blockNumber(nodes: [node1, node2], transport: transport)

        XCTAssertEqual(transport.calls.first?.timeout, RpcFailoverExecutor.multiNodeTimeout)
    }

    // MARK: Requests that must not be resent

    func testNotSafeToResendIsNotResentAfterTimeout() async {
        let transport = FakeTransport([
            node1.url: [.failure(URLError(.timedOut))],
            node2.url: [.success(Self.result("0x10"))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1, node2], transport: transport, isSafeToResend: false)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
        XCTAssertEqual(ordered([node1, node2]), [node2, node1])
    }

    func testNotSafeToResendIsNotResentAfterServerError() async {
        let transport = FakeTransport([
            node1.url: [.failure(NetworkManager.ResponseError(statusCode: 502, json: nil, rawData: nil))],
            node2.url: [.success(Self.result("0x10"))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1, node2], transport: transport, isSafeToResend: false)
            XCTFail("Expected an error")
        } catch {}

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
    }

    func testNotSafeToResendMovesOnAfterConnectFailure() async throws {
        let transport = FakeTransport([
            node1.url: [.failure(URLError(.cannotConnectToHost))],
            node2.url: [.success(Self.result("0x10"))],
        ])

        let value = try await blockNumber(nodes: [node1, node2], transport: transport, isSafeToResend: false)

        XCTAssertEqual(value, 16)
        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url, node2.url])
    }

    func testNotSafeToResendMovesOnAfterRateLimit() async throws {
        let transport = FakeTransport([
            node1.url: [.failure(NetworkManager.ResponseError(statusCode: 429, json: nil, rawData: nil))],
            node2.url: [.success(Self.result("0x10"))],
        ])

        let value = try await blockNumber(nodes: [node1, node2], transport: transport, isSafeToResend: false)

        XCTAssertEqual(value, 16)
        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url, node2.url])
    }

    func testNotSafeToResendIsNotResentAfterClientErrorWithoutBody() async {
        let transport = FakeTransport([
            node1.url: [.failure(NetworkManager.ResponseError(statusCode: 403, json: nil, rawData: nil))],
            node2.url: [.success(Self.result("0x10"))],
        ])

        do {
            _ = try await blockNumber(nodes: [node1, node2], transport: transport, isSafeToResend: false)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual((error as? NetworkManager.ResponseError)?.statusCode, 403)
        }

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
    }

    func testSafeRequestMovesOnAfterClientErrorWithoutBody() async throws {
        let transport = FakeTransport([
            node1.url: [.failure(NetworkManager.ResponseError(statusCode: 404, json: nil, rawData: nil))],
            node2.url: [.success(Self.result("0x10"))],
        ])

        let value = try await blockNumber(nodes: [node1, node2], transport: transport)

        XCTAssertEqual(value, 16)
        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url, node2.url])
    }

    // MARK: Nodes

    func testPerNodeCredentialsReachTransportUnchanged() async throws {
        let transport = FakeTransport([
            node1.url: [.failure(URLError(.cannotConnectToHost))],
            node2.url: [.failure(URLError(.cannotConnectToHost))],
            node3.url: [.success(Self.result("0x1"))],
        ])

        _ = try await blockNumber(nodes: [node1, node2, node3], transport: transport)

        XCTAssertEqual(transport.calls.map(\.node), [node1, node2, node3])
        XCTAssertEqual(transport.calls.map(\.attempt), [0, 0, 0])
        XCTAssertEqual(transport.calls[0].node.auth, "secret1")
        XCTAssertEqual(transport.calls[0].node.headers, [:])
        XCTAssertEqual(transport.calls[0].node.apiKeys, [])
        XCTAssertNil(transport.calls[1].node.auth)
        XCTAssertEqual(transport.calls[1].node.headers, ["X-API-Key": "key2"])
        XCTAssertEqual(transport.calls[2].node.apiKeys, ["grid1", "grid2"])
        XCTAssertNil(transport.calls[2].node.auth)
    }

    func testEmptyNodeListThrowsNoNodes() async {
        do {
            _ = try await blockNumber(nodes: [], transport: FakeTransport([:]))
            XCTFail("Expected an error")
        } catch TronNodeProvider.RequestError.noNodes {
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    // MARK: Helpers

    private func rpcErrorMessage(_ error: Error) -> String? {
        guard case let JsonRpcResponse.ResponseError.rpcError(rpcError) = error else {
            return nil
        }

        return rpcError.message
    }

    private static func result(_ value: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": 1, "result": value]
    }

    private static func error(code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": 1, "error": ["code": code, "message": message]]
    }
}

final class FakeTransport: INodeTransport {
    struct Call {
        let node: RpcNode
        let request: NodeRequest
        let attempt: Int
        let timeout: TimeInterval?
    }

    // Responses per node, consumed in order; the last one repeats.
    private var responses: [URL: [Result<Any, Error>]]
    private(set) var calls = [Call]()
    var cancelCurrentTaskOnSend = false

    init(_ responses: [URL: [Result<Any, Error>]]) {
        self.responses = responses
    }

    func send(node: RpcNode, request: NodeRequest, attempt: Int, timeout: TimeInterval?) async throws -> Any {
        calls.append(Call(node: node, request: request, attempt: attempt, timeout: timeout))

        if cancelCurrentTaskOnSend {
            withUnsafeCurrentTask { $0?.cancel() }
        }

        guard var nodeResponses = responses[node.url], let response = nodeResponses.first else {
            throw URLError(.cannotFindHost)
        }

        if nodeResponses.count > 1 {
            nodeResponses.removeFirst()
            responses[node.url] = nodeResponses
        }

        return try response.get()
    }
}
