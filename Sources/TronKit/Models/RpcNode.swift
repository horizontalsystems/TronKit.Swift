import Foundation

/// One HTTP node serving both the JSON-RPC (`/jsonrpc`) and the full-node (`/wallet/*`) API at the same base URL.
public struct RpcNode: Equatable, Sendable {
    public let url: URL
    /// Sent as `TRON-PRO-API-KEY`, rotated per request; empty strings are ignored.
    public let apiKeys: [String]
    /// Sent as Basic authorization (the string, base64-encoded).
    public let auth: String?
    public let headers: [String: String]
    /// A node the user added; its success is not trusted enough to blame a predefined node for an error reply.
    public let isUserAdded: Bool

    public init(url: URL, apiKeys: [String] = [], auth: String? = nil, headers: [String: String] = [:], isUserAdded: Bool = false) {
        self.url = url
        self.apiKeys = apiKeys
        self.auth = auth
        self.headers = headers
        self.isUserAdded = isUserAdded
    }

    /// The network's official TronGrid node with the given API keys.
    public static func tronGrid(network: Network, apiKeys: [String], isUserAdded: Bool = false) -> RpcNode {
        RpcNode(url: URL(string: network.tronGridUrl)!, apiKeys: apiKeys, isUserAdded: isUserAdded)
    }

    /// One node per URL; the API keys, auth and headers go to the first node only, the others have no credentials.
    static func nodes(urls: [URL], apiKeys: [String], auth: String?, headers: [String: String]) -> [RpcNode] {
        urls.enumerated().map { index, url in
            index == 0 ? RpcNode(url: url, apiKeys: apiKeys, auth: auth, headers: headers) : RpcNode(url: url)
        }
    }

    /// Identifies the node's backend: spellings of one URL that differ only in scheme or host letter case, or in a
    /// trailing slash on the path, give the same key.
    public var normalizedKey: String {
        Self.normalizedKey(url: url)
    }

    /// The URL with its scheme and host lowercased and a single trailing slash on the path dropped; the port, path and
    /// query are unchanged.
    public static func normalizedKey(url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }

        components.scheme = components.scheme?.lowercased()
        components.percentEncodedHost = components.percentEncodedHost?.lowercased()

        if components.percentEncodedPath.hasSuffix("/") {
            components.percentEncodedPath = String(components.percentEncodedPath.dropLast())
        }

        return components.string ?? url.absoluteString
    }
}
