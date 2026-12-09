import Foundation
@testable import TronKit
import XCTest

final class TronNodeProviderBroadcastTests: XCTestCase {
    private let node1 = RpcNode(url: URL(string: "https://node1.example")!)
    private let node2 = RpcNode(url: URL(string: "https://node2.example")!)
    private let node3 = RpcNode(url: URL(string: "https://node3.example")!)

    private let scope = NodeRequest.Style.fullNode
    private var health: RpcNodeHealth!

    override func setUp() {
        super.setUp()
        let now = Date()
        health = RpcNodeHealth(now: { now })
    }

    private func broadcast(nodes: [RpcNode], transport: FakeTransport) async throws {
        let provider = TronNodeProvider(nodes: nodes, transport: transport, health: health)
        try await provider.broadcastTransaction(hexData: Data([0x0A, 0x02]))
    }

    private func ordered(_ nodes: [RpcNode]) -> [RpcNode] {
        health.ordered(nodes, scope: scope)
    }

    func testResultTrueIsSuccess() async throws {
        let transport = FakeTransport([
            node1.url: [.success(["result": true, "txid": "abcd"])],
        ])

        try await broadcast(nodes: [node1, node2], transport: transport)

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
        XCTAssertEqual(transport.calls.first?.request.path, "wallet/broadcasthex")
        XCTAssertEqual(transport.calls.first?.request.isSafeToResend, false)
    }

    func testDuplicateTransactionIsSuccess() async throws {
        let transport = FakeTransport([
            node1.url: [.success(["code": "DUP_TRANSACTION_ERROR", "txid": "abcd", "message": hex("Dup transaction.")])],
        ])

        try await broadcast(nodes: [node1, node2], transport: transport)

        XCTAssertEqual(transport.calls.count, 1)
    }

    func testReplyWithoutResultOrCodeIsSuccess() async throws {
        let transport = FakeTransport([
            node1.url: [.success(["txid": "abcd"])],
        ])

        try await broadcast(nodes: [node1, node2], transport: transport)

        XCTAssertEqual(transport.calls.count, 1)
    }

    func testSignatureErrorIsThrownAndNotResent() async {
        let transport = FakeTransport([
            node1.url: [.success(["code": "SIGERROR", "txid": "abcd", "message": hex("validate signature error")])],
            node2.url: [.success(["result": true])],
        ])

        do {
            try await broadcast(nodes: [node1, node2], transport: transport)
            XCTFail("Expected an error")
        } catch let TronNodeProvider.RequestError.fullNodeApiError(code, message) {
            XCTAssertEqual(code, "SIGERROR")
            XCTAssertEqual(message, "validate signature error")
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    func testResultFalseWithPlainMessageIsThrown() async {
        let transport = FakeTransport([
            node1.url: [.success(["result": false, "code": "CONTRACT_VALIDATE_ERROR", "message": "Contract validate error : No contract!"])],
        ])

        do {
            try await broadcast(nodes: [node1], transport: transport)
            XCTFail("Expected an error")
        } catch let TronNodeProvider.RequestError.fullNodeApiError(code, message) {
            XCTAssertEqual(code, "CONTRACT_VALIDATE_ERROR")
            XCTAssertEqual(message, "Contract validate error : No contract!")
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        XCTAssertEqual(transport.calls.count, 1)
    }

    func testErrorBodyIsThrown() async {
        let transport = FakeTransport([
            node1.url: [.success(["Error": "class java.lang.IllegalArgumentException : invalid transaction"])],
            node2.url: [.success(["result": true])],
        ])

        do {
            try await broadcast(nodes: [node1, node2], transport: transport)
            XCTFail("Expected an error")
        } catch let TronNodeProvider.RequestError.fullNodeApiError(code, _) {
            XCTAssertEqual(code, "Error")
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
    }

    func testServerBusyMovesToNextNode() async throws {
        let transport = FakeTransport([
            node1.url: [.success(["code": "SERVER_BUSY", "message": hex("Server busy.")])],
            node2.url: [.success(["result": true])],
        ])

        try await broadcast(nodes: [node1, node2], transport: transport)

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url, node2.url])
        XCTAssertEqual(ordered([node1, node3]), [node3, node1])
    }

    func testTaposErrorMovesToNextNodeWithoutPenalty() async throws {
        let transport = FakeTransport([
            node1.url: [.success(["code": "TAPOS_ERROR", "message": hex("Tapos check error")])],
            node2.url: [.success(["result": true])],
        ])

        try await broadcast(nodes: [node1, node2], transport: transport)

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url, node2.url])
        XCTAssertEqual(ordered([node1, node3]), [node1, node3])
    }

    func testTimeoutIsNotResent() async {
        let transport = FakeTransport([
            node1.url: [.failure(URLError(.timedOut))],
            node2.url: [.success(["result": true])],
        ])

        do {
            try await broadcast(nodes: [node1, node2], transport: transport)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }

        XCTAssertEqual(transport.calls.map(\.node.url), [node1.url])
    }

    func testHexMessageIsDecoded() {
        XCTAssertEqual(TronNodeProvider.decodedMessage(hex("Transaction expired")), "Transaction expired")
        XCTAssertEqual(TronNodeProvider.decodedMessage("Contract validate error : No contract!"), "Contract validate error : No contract!")
        XCTAssertEqual(TronNodeProvider.decodedMessage("abc"), "abc")
        XCTAssertEqual(TronNodeProvider.decodedMessage(nil), "")
    }

    func testNodeMessageIsSanitized() {
        XCTAssertEqual(TronNodeProvider.decodedMessage("Send\u{202E}gnp.exe\u{2066}x\u{200B}\n\u{0007}done"), "Sendgnp.exexdone")
        XCTAssertEqual(TronNodeProvider.decodedMessage(hex("bad\u{202D}\r\ttext")), "badtext")
        XCTAssertEqual(TronNodeProvider.decodedMessage(String(repeating: "é", count: 300)).count, TronNodeProvider.maxMessageLength)
        XCTAssertEqual(TronNodeProvider.decodedMessage(hex(String(repeating: "a", count: 1000))).count, TronNodeProvider.maxMessageLength)
    }

    func testErrorBodyMessageIsSanitized() async {
        let transport = FakeTransport([
            node1.url: [.success(["Error": "invalid\u{202E} transaction" + String(repeating: "x", count: 500)])],
        ])

        do {
            try await broadcast(nodes: [node1], transport: transport)
            XCTFail("Expected an error")
        } catch let TronNodeProvider.RequestError.fullNodeApiError(_, message) {
            XCTAssertEqual(message.count, TronNodeProvider.maxMessageLength)
            XCTAssertTrue(message.hasPrefix("invalid transaction"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    private func hex(_ text: String) -> String {
        Data(text.utf8).map { String(format: "%02x", $0) }.joined()
    }
}
