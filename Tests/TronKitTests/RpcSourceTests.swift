import Foundation
@testable import TronKit
import XCTest

final class RpcSourceTests: XCTestCase {
    func testUrlsInitGivesCredentialsToFirstNodeOnly() throws {
        let url1 = try XCTUnwrap(URL(string: "https://node1.example"))
        let url2 = try XCTUnwrap(URL(string: "https://node2.example"))
        let url3 = try XCTUnwrap(URL(string: "https://node3.example"))

        let source = RpcSource(urls: [url1, url2, url3], apiKeys: ["key"], auth: "user:password", headers: ["X-API-Key": "secret"])

        XCTAssertEqual(source.nodes, [
            RpcNode(url: url1, apiKeys: ["key"], auth: "user:password", headers: ["X-API-Key": "secret"]),
            RpcNode(url: url2),
            RpcNode(url: url3),
        ])
    }
}
