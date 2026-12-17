import Foundation
import GRDB
@testable import TronKit
import XCTest

final class StorageDecodingTests: XCTestCase {
    func testInvalidAddressBlobThrows() throws {
        let database = try TestDatabase()
        let storage = try transactionStorage(database: database)
        let hash = try saveTransaction(storage: storage)
        try database.execute(
            "INSERT INTO internal_transactions (internalTxId, transactionHash, timestamp, \"from\", \"to\", value) VALUES ('id', ?, 1, ?, ?, 1)",
            arguments: [hash, Data([0x01, 0x02]), Data()]
        )

        XCTAssertThrowsError(try storage.internalTransactions())
        XCTAssertThrowsError(try storage.internalTransactions(hashes: [hash]))
    }

    func testNonNumericBalanceThrows() throws {
        let database = try TestDatabase()
        let storage = try AccountInfoStorage(databaseDirectoryUrl: database.directory, databaseFileName: database.fileName)
        try database.execute("INSERT INTO balances (id, balance) VALUES ('TRX', 'abc'), ('trc20/token', 'abc')")

        XCTAssertThrowsError(try storage.trxBalance())
        XCTAssertThrowsError(try storage.trc20Balance(address: "token"))
    }

    func testTagTokensSkipsUnknownProtocol() throws {
        let database = try TestDatabase()
        let storage = try transactionStorage(database: database)
        let hash = try saveTransaction(storage: storage)
        try database.execute(
            "INSERT INTO transactionTag (transactionHash, type, protocol) VALUES (?, 'incoming', 'newProtocol'), (?, 'incoming', 'native')",
            arguments: [hash, hash]
        )

        XCTAssertEqual(try storage.tagTokens().map(\.protocol), [.native])
    }

    // MARK: - helpers

    private func transactionStorage(database: TestDatabase) throws -> TransactionStorage {
        try TransactionStorage(databaseDirectoryUrl: database.directory, databaseFileName: database.fileName)
    }

    private func saveTransaction(storage: TransactionStorage) throws -> Data {
        let hash = Data([0xA1])
        try storage.save(transactions: [Transaction(hash: hash, timestamp: 1, isFailed: false, confirmed: true)], replaceOnConflict: true)
        return hash
    }
}
