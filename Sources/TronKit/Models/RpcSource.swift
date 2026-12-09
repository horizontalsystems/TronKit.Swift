import Foundation

/// The nodes the kit sends its JSON-RPC and full-node requests to. A single node is used alone; with several nodes each
/// request goes to the first healthy one and moves to the next on a node fault.
public struct RpcSource: Sendable {
    public let nodes: [RpcNode]

    public init(nodes: [RpcNode]) {
        self.nodes = nodes
    }

    /// One node per URL. The API keys, auth and headers go to the node of `urls[0]` only; the other URLs become nodes
    /// without credentials, so a secret meant for one backend is never sent to another. For credentials on more than
    /// one node use `init(nodes:)`.
    public init(urls: [URL], apiKeys: [String] = [], auth: String? = nil, headers: [String: String] = [:]) {
        self.init(nodes: RpcNode.nodes(urls: urls, apiKeys: apiKeys, auth: auth, headers: headers))
    }

    public static func tronGrid(network: Network, apiKeys: [String]) -> RpcSource {
        RpcSource(nodes: [.tronGrid(network: network, apiKeys: apiKeys)])
    }
}
