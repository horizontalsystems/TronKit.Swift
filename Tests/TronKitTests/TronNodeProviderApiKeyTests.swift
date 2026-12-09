import Foundation
@testable import HsToolKit
@testable import TronKit
import XCTest

final class TronNodeProviderApiKeyTests: XCTestCase {
    private let node = RpcNode(url: URL(string: "https://grid.example")!, apiKeys: ["key1", "", "key2"])

    func testKeyFollowsOffsetAndAttemptSkippingEmptyKeys() {
        XCTAssertEqual(TronNodeProvider.apiKey(node: node, offset: 0, attempt: 0), "key1")
        XCTAssertEqual(TronNodeProvider.apiKey(node: node, offset: 0, attempt: 1), "key2")
        XCTAssertEqual(TronNodeProvider.apiKey(node: node, offset: 1, attempt: 0), "key2")
        XCTAssertEqual(TronNodeProvider.apiKey(node: node, offset: 1, attempt: 1), "key1")
        XCTAssertEqual(TronNodeProvider.apiKey(node: node, offset: Int.max, attempt: 2), TronNodeProvider.apiKey(node: node, offset: Int.max, attempt: 0))
    }

    func testNodeWithoutKeysHasNoKey() throws {
        let bare = try RpcNode(url: XCTUnwrap(URL(string: "https://bare.example")), apiKeys: ["", ""])

        XCTAssertNil(TronNodeProvider.apiKey(node: bare, offset: 3, attempt: 1))
    }

    func testRequestsTakeKeysInTurn() async throws {
        let transport = KeyRecordingTransport(responses: [
            "wallet/getchainparameters": [.success(["chainParameter": [[String: Any]]()])],
        ])
        let provider = TronNodeProvider(nodes: [node], transport: transport, health: RpcNodeHealth(now: Date.init))

        _ = try await provider.fetchChainParameters()
        _ = try await provider.fetchChainParameters()
        _ = try await provider.fetchChainParameters()

        XCTAssertEqual(transport.sends.map(\.key), ["key1", "key2", "key1"])
    }

    func testRetryOfRateLimitedRequestUsesAnotherKeyWhenAnotherRequestRotatesInBetween() async throws {
        let transport = KeyRecordingTransport(responses: [
            "wallet/getaccount": [.failure(NetworkManager.ResponseError(statusCode: 429, json: nil, rawData: nil)), .success(["balance": 5])],
            "wallet/getchainparameters": [.success(["chainParameter": [[String: Any]]()])],
        ])
        let provider = TronNodeProvider(nodes: [node], transport: transport, health: RpcNodeHealth(now: Date.init))

        // While the first attempt of `getaccount` is out, another request goes through the same provider
        transport.onFirstSend = {
            _ = try? await provider.fetchChainParameters()
        }

        let account = try await provider.fetchAccount(address: "T...")

        XCTAssertEqual(account?.balance, 5)
        XCTAssertEqual(transport.sends.map(\.path), ["wallet/getaccount", "wallet/getchainparameters", "wallet/getaccount"])

        let accountKeys = transport.sends.filter { $0.path == "wallet/getaccount" }.map(\.key)
        XCTAssertEqual(accountKeys, ["key1", "key2"])
    }
}

private final class KeyRecordingTransport: INodeTransport {
    struct Send {
        let path: String
        let key: String?
    }

    // Responses per path, consumed in order; the last one repeats.
    private var responses: [String: [Result<Any, Error>]]
    private(set) var sends = [Send]()
    var onFirstSend: (() async -> Void)?

    init(responses: [String: [Result<Any, Error>]]) {
        self.responses = responses
    }

    func send(node: RpcNode, request: NodeRequest, attempt: Int, timeout _: TimeInterval?) async throws -> Any {
        sends.append(Send(path: request.path, key: TronNodeProvider.apiKey(node: node, offset: request.apiKeyOffset, attempt: attempt)))

        if let onFirstSend {
            self.onFirstSend = nil
            await onFirstSend()
        }

        guard var pathResponses = responses[request.path], let response = pathResponses.first else {
            throw URLError(.cannotFindHost)
        }

        if pathResponses.count > 1 {
            pathResponses.removeFirst()
            responses[request.path] = pathResponses
        }

        return try response.get()
    }
}
