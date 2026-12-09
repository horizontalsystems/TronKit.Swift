import Foundation
@testable import TronKit
import XCTest

private final class Clock {
    var now = Date(timeIntervalSince1970: 1_000_000)
}

final class RpcNodeHealthTests: XCTestCase {
    private let clock = Clock()
    private var health: RpcNodeHealth!

    private let scope = NodeRequest.Style.jsonRpc
    private let node1 = RpcNode(url: URL(string: "https://node1.example")!)
    private let node2 = RpcNode(url: URL(string: "https://node2.example")!)
    private let node3 = RpcNode(url: URL(string: "https://node3.example")!)
    private let plainSpelling = RpcNode(url: URL(string: "https://node1.example/rpc")!)
    private let otherSpelling = RpcNode(url: URL(string: "HTTPS://Node1.Example/rpc/")!)

    override func setUp() {
        super.setUp()
        health = RpcNodeHealth(now: { [clock] in clock.now })
    }

    private func advance(_ seconds: TimeInterval) {
        clock.now = clock.now.addingTimeInterval(seconds)
    }

    private func ordered(_ nodes: [RpcNode]) -> [RpcNode] {
        health.ordered(nodes, scope: scope)
    }

    private func fail(_ node: RpcNode, rateLimited: Bool = false) {
        health.reportFailure(url: node.url, rateLimited: rateLimited, scope: scope)
    }

    func testHealthyNodesKeepDeclaredOrder() {
        XCTAssertEqual(ordered([node1, node2, node3]), [node1, node2, node3])
    }

    func testFailedNodeMovesBehindHealthyNodes() {
        fail(node1)

        XCTAssertEqual(ordered([node1, node2, node3]), [node2, node3, node1])
    }

    func testCooldownStartsAt30Seconds() {
        fail(node1)

        advance(29)
        XCTAssertEqual(ordered([node1, node2]), [node2, node1])

        advance(2)
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    func testCooldownDoublesOnConsecutiveFailures() {
        fail(node1)
        fail(node1)

        advance(59)
        XCTAssertEqual(ordered([node1, node2]), [node2, node1])

        advance(2)
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    func testCooldownIsCappedAt600Seconds() {
        for _ in 0 ..< 20 {
            fail(node1)
        }

        advance(599)
        XCTAssertEqual(ordered([node1, node2]), [node2, node1])

        advance(2)
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    func testRateLimitCooldownStartsAt60Seconds() {
        fail(node1, rateLimited: true)

        advance(59)
        XCTAssertEqual(ordered([node1, node2]), [node2, node1])

        advance(2)
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    func testSuccessClearsFailureCount() {
        fail(node1)
        fail(node1)
        health.reportSuccess(url: node1.url, scope: scope)

        XCTAssertEqual(ordered([node1, node2]), [node1, node2])

        fail(node1)

        advance(31)
        XCTAssertEqual(ordered([node1, node2]), [node1, node2])
    }

    func testNodeReturnsToItsPriorityAfterCooldown() {
        fail(node2)
        XCTAssertEqual(ordered([node1, node2, node3]), [node1, node3, node2])

        advance(31)
        XCTAssertEqual(ordered([node1, node2, node3]), [node1, node2, node3])
    }

    func testSpellingsOfOneUrlShareHealth() {
        fail(otherSpelling)

        XCTAssertEqual(ordered([plainSpelling, node2]), [node2, plainSpelling])

        health.reportSuccess(url: plainSpelling.url, scope: scope)

        XCTAssertEqual(ordered([otherSpelling, node2]), [otherSpelling, node2])
    }

    func testNormalizedKeyKeepsPortPathAndQuery() throws {
        let mixedCase = try XCTUnwrap(URL(string: "HTTPS://Host.Example:8545/Path/?Key=V"))
        let rootWithSlash = try XCTUnwrap(URL(string: "https://host.example/"))
        let root = try XCTUnwrap(URL(string: "https://host.example"))
        let lowerPath = try XCTUnwrap(URL(string: "https://host.example/a"))
        let upperPath = try XCTUnwrap(URL(string: "https://host.example/A"))

        XCTAssertEqual(RpcNode.normalizedKey(url: mixedCase), "https://host.example:8545/Path?Key=V")
        XCTAssertEqual(RpcNode.normalizedKey(url: rootWithSlash), RpcNode.normalizedKey(url: root))
        XCTAssertNotEqual(RpcNode.normalizedKey(url: lowerPath), RpcNode.normalizedKey(url: upperPath))
    }

    func testAllCoolingNodesAreOrderedBySoonestExpiry() {
        fail(node1, rateLimited: true) // until +60
        fail(node2) // until +30
        advance(10)
        fail(node3) // until +40

        XCTAssertEqual(ordered([node1, node2, node3]), [node2, node3, node1])
    }

    func testFailureInOneScopeDoesNotMoveNodeInOtherScope() {
        health.reportFailure(url: node1.url, rateLimited: false, scope: .jsonRpc)

        XCTAssertEqual(health.ordered([node1, node2], scope: .jsonRpc), [node2, node1])
        XCTAssertEqual(health.ordered([node1, node2], scope: .fullNode), [node1, node2])
    }

    func testSuccessInOneScopeDoesNotClearOtherScope() {
        health.reportFailure(url: node1.url, rateLimited: false, scope: .jsonRpc)
        health.reportSuccess(url: node1.url, scope: .fullNode)

        XCTAssertEqual(health.ordered([node1, node2], scope: .jsonRpc), [node2, node1])
    }
}
