import Foundation
import GRDB
@testable import TronKit
import XCTest

final class TransactionManagerPendingTests: XCTestCase {
    // MARK: - handle(pendingHash:) inject-once guard

    func testInjectPending_insertsPendingRow() throws {
        let (manager, storage) = try makeManager()
        let hash = Data([0xA1])
        manager.handle(pendingHash: hash, timestamp: 100, contractsMap: [[String: Any]]())
        let row = try XCTUnwrap(storage.transaction(hash: hash))
        XCTAssertFalse(row.confirmed)
        XCTAssertEqual(row.timestamp, 100)
    }

    func testInjectPending_secondInjectDoesNotOverwrite() throws {
        let (manager, storage) = try makeManager()
        let hash = Data([0xA2])
        manager.handle(pendingHash: hash, timestamp: 100, contractsMap: [[String: Any]]())
        manager.handle(pendingHash: hash, timestamp: 999, contractsMap: [[String: Any]]())
        let row = try XCTUnwrap(storage.transaction(hash: hash))
        XCTAssertEqual(row.timestamp, 100) // guard: existing row not overwritten
    }

    func testInjectPending_doesNotDowngradeConfirmed() throws {
        let (manager, storage) = try makeManager()
        let hash = Data([0xA3])
        try storage.save(transactions: [confirmed(hash: hash)])
        manager.handle(pendingHash: hash, timestamp: 999, contractsMap: [[String: Any]]())
        let row = try XCTUnwrap(storage.transaction(hash: hash))
        XCTAssertTrue(row.confirmed) // guard: confirmed row never downgraded to pending
    }

    func testInjectPending_existenceReadFails_doesNotOverwriteConfirmed() throws {
        let database = try TestDatabase()
        let (manager, storage) = try makeManager(database: database)
        let hash = Data([0xA4])
        try storage.save(transactions: [confirmed(hash: hash)])
        try database.execute("UPDATE transactions SET timestamp = 'not a number'")
        XCTAssertThrowsError(try storage.transaction(hash: hash))

        manager.handle(pendingHash: hash, timestamp: 999, contractsMap: [[String: Any]]())

        XCTAssertEqual(try database.int("SELECT COUNT(*) FROM transactions WHERE confirmed = 1 AND timestamp = 'not a number'"), 1)
    }

    // MARK: - handle(newTransaction:)

    func testSent_replacesPendingButNotConfirmed() throws {
        let (manager, storage) = try makeManager()
        let pendingHash = Data([0xC1])
        let confirmedHash = Data([0xC2])
        try storage.save(transactions: [pending(hash: pendingHash), confirmed(hash: confirmedHash)])

        for hash in [pendingHash, confirmedHash] {
            try manager.handle(newTransaction: created(hash: hash, timestamp: 999))
        }

        XCTAssertEqual(try storage.transaction(hash: pendingHash)?.timestamp, 999)
        let row = try XCTUnwrap(storage.transaction(hash: confirmedHash))
        XCTAssertTrue(row.confirmed)
        XCTAssertEqual(row.timestamp, 100)
    }

    // MARK: - markFailed (fail-flip)

    func testMarkFailed_flipsPendingToFailed() throws {
        let (manager, storage) = try makeManager()
        let hash = Data([0xB1])
        try storage.save(transactions: [pending(hash: hash)])
        manager.markFailed(hash: hash)
        let row = try XCTUnwrap(storage.transaction(hash: hash))
        XCTAssertTrue(row.isFailed)
        XCTAssertFalse(row.confirmed)
    }

    func testMarkFailed_noOpOnConfirmed() throws {
        let (manager, storage) = try makeManager()
        let hash = Data([0xB2])
        try storage.save(transactions: [confirmed(hash: hash)])
        manager.markFailed(hash: hash)
        let row = try XCTUnwrap(storage.transaction(hash: hash))
        XCTAssertFalse(row.isFailed) // never override a real confirm
    }

    // MARK: - saveProcessed

    func testSaveProcessed_secondCallForTheSameRowDoesNothing() throws {
        let database = try TestDatabase()
        let (_, storage) = try makeManager(database: database)
        let hash = Data([0xD1])
        try storage.save(transactions: [confirmed(hash: hash)])
        let row = try XCTUnwrap(storage.transaction(hash: hash))

        func saveProcessed() throws -> Set<Data> {
            let tag = TransactionTagRecord(transactionHash: hash, tag: TransactionTag(type: .incoming, protocol: .native))
            return try storage.saveProcessed([(transaction: row, tags: [tag])])
        }

        XCTAssertEqual(try saveProcessed(), [hash])
        XCTAssertEqual(try saveProcessed(), [])
        XCTAssertEqual(try database.int("SELECT COUNT(*) FROM transactionTag"), 1)
    }

    // MARK: - helpers

    private func makeManager(database: TestDatabase? = nil) throws -> (TransactionManager, TransactionStorage) {
        let database = try database ?? TestDatabase()
        let storage = try TransactionStorage(databaseDirectoryUrl: database.directory, databaseFileName: database.fileName)
        let address = try Address(address: "TC54MPJhefAw3De5KLHzox4rNwvTNHfAvP")
        let decorationManager = DecorationManager(userAddress: address, storage: storage)
        let manager = TransactionManager(userAddress: address, storage: storage, decorationManager: decorationManager)
        return (manager, storage)
    }

    private func created(hash: Data, timestamp: Int) throws -> CreatedTransactionResponse {
        try .fake(hash: hash, timestamp: timestamp)
    }

    private func pending(hash: Data) -> Transaction {
        Transaction(
            hash: hash, timestamp: 100, isFailed: false, blockNumber: nil, confirmed: false,
            fee: nil, netUsage: nil, netFee: nil, energyUsage: nil, energyFee: nil, energyUsageTotal: nil,
            contractsRaw: nil
        )
    }

    private func confirmed(hash: Data) -> Transaction {
        Transaction(hash: hash, timestamp: 100, isFailed: false, confirmed: true)
    }
}
