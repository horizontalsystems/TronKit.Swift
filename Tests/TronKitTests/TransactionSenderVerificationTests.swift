import CryptoKit
import Foundation
@testable import TronKit
import XCTest

final class TransactionSenderVerificationTests: XCTestCase {
    private let rawDataHex = Data([0x0A, 0x02, 0x0A, 0xDD, 0x22, 0x08, 0x6C, 0x27, 0x63, 0xAB, 0xAD, 0xF9, 0xED, 0x29])
    private let otherRawDataHex = Data([0x0A, 0x02, 0x8E, 0x3C, 0x22, 0x08, 0xA1, 0xB2, 0xC3, 0xD4, 0xE5, 0xF6, 0x07, 0x18])

    func testMatchingHashIsReturned() throws {
        let txID = Data(SHA256.hash(data: rawDataHex))

        XCTAssertEqual(try TransactionSender.verifiedHash(rawDataHex: rawDataHex, txID: txID), txID)
    }

    func testMismatchedTxIdThrows() throws {
        let txID = Data(SHA256.hash(data: otherRawDataHex))

        XCTAssertThrowsError(try TransactionSender.verifiedHash(rawDataHex: rawDataHex, txID: txID)) { error in
            guard case Kit.SendError.abnormalSend = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }
}
