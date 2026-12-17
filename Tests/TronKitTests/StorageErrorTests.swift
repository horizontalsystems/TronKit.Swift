import BigInt
import Foundation
import GRDB
@testable import TronKit
import XCTest

final class StorageErrorTests: XCTestCase {
    // MARK: - Opening

    func testInitInMissingDirectoryThrows() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        assertOpeningThrows(directory: directory, fileName: "test")
    }

    func testInitOnGarbageFileThrows() throws {
        let database = try TestDatabase()
        try Data(repeating: 0xAB, count: 4096).write(to: database.url)

        assertOpeningThrows(directory: database.directory, fileName: database.fileName)
    }

    // MARK: - Writes

    func testAccountInfoStorageRejectedWriteThrows() throws {
        let database = try TestDatabase()
        let storage = try AccountInfoStorage(databaseDirectoryUrl: database.directory, databaseFileName: database.fileName)
        try database.rejectInserts(table: "balances")

        XCTAssertThrowsError(try storage.save(trxBalance: 1))
        XCTAssertThrowsError(try storage.save(trc20Balance: 1, address: "token"))
        XCTAssertThrowsError(try storage.save(trxBalance: 1, trc20Balances: ["token": 1]))
    }

    func testSyncerStorageRejectedWriteThrows() throws {
        let database = try TestDatabase()
        let storage = try SyncerStorage(databaseDirectoryUrl: database.directory, databaseFileName: database.fileName)
        try database.rejectInserts(table: "last_block_height")
        try database.rejectInserts(table: "transaction_sync_timestamps")
        try database.rejectInserts(table: "chain_parameters")

        XCTAssertThrowsError(try storage.save(lastBlockHeight: 1))
        XCTAssertThrowsError(try storage.save(apiPath: "trc20", lastTransactionTimestamp: 1))
        XCTAssertThrowsError(try storage.saveChainParameter(key: "getEnergyFee", value: 1))
    }

    func testTransactionStorageRejectedWriteThrows() throws {
        let database = try TestDatabase()
        let storage = try TransactionStorage(databaseDirectoryUrl: database.directory, databaseFileName: database.fileName)
        try database.rejectInserts(table: "transactions")

        XCTAssertThrowsError(try storage.save(transactions: [transaction(hash: 1)], replaceOnConflict: true))
        XCTAssertThrowsError(try storage.save(transactions: [transaction(hash: 1)], replaceOnConflict: false))
    }

    /// The save reads before it writes, so it needs both the busy timeout and immediate transactions: the other
    /// connection commits a change after the save has started.
    func testSaveWaitsForAnotherConnection() throws {
        let database = try TestDatabase()
        let storage = try TransactionStorage(databaseDirectoryUrl: database.directory, databaseFileName: database.fileName)
        try storage.save(transactions: [transaction(hash: 1)], replaceOnConflict: true)

        let locked = expectation(description: "locked")
        let released = expectation(description: "released")
        let other = try DatabaseQueue(path: database.url.path)

        DispatchQueue.global().async {
            do {
                try other.inDatabase { db in
                    try db.execute(sql: "BEGIN IMMEDIATE")
                    try db.execute(sql: "UPDATE transactions SET timestamp = timestamp + 1")
                    locked.fulfill()
                    Thread.sleep(forTimeInterval: 0.3)
                    try db.execute(sql: "COMMIT")
                }
            } catch {
                XCTFail("\(error)")
            }
            released.fulfill()
        }

        wait(for: [locked], timeout: 5)
        XCTAssertNoThrow(try storage.save(transactions: [transaction(hash: 2)], replaceOnConflict: false))
        wait(for: [released], timeout: 5)

        XCTAssertEqual(try database.int("SELECT COUNT(*) FROM transactions"), 2)
    }

    // MARK: - helpers

    private func assertOpeningThrows(directory: URL, fileName: String, line: UInt = #line) {
        XCTAssertThrowsError(try AccountInfoStorage(databaseDirectoryUrl: directory, databaseFileName: fileName), line: line)
        XCTAssertThrowsError(try SyncerStorage(databaseDirectoryUrl: directory, databaseFileName: fileName), line: line)
        XCTAssertThrowsError(try TransactionStorage(databaseDirectoryUrl: directory, databaseFileName: fileName), line: line)
    }

    private func transaction(hash: UInt8) -> Transaction {
        Transaction(hash: Data([hash]), timestamp: 100, isFailed: false, confirmed: true)
    }
}

/// A database file in its own directory, changed through a second connection to make the kit's storage fail
struct TestDatabase {
    let directory: URL
    let fileName = "test"

    var url: URL {
        directory.appendingPathComponent("\(fileName).sqlite")
    }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func execute(_ sql: String, arguments: StatementArguments = StatementArguments()) throws {
        try DatabaseQueue(path: url.path).write { db in
            try db.execute(sql: sql, arguments: arguments)
        }
    }

    func int(_ sql: String) throws -> Int? {
        try DatabaseQueue(path: url.path).read { db in
            try Int.fetchOne(db, sql: sql)
        }
    }

    func rejectInserts(table: String) throws {
        try execute("CREATE TRIGGER fail_\(table) BEFORE INSERT ON \(table) BEGIN SELECT RAISE(ABORT, 'test'); END")
    }

    func allowInserts(table: String) throws {
        try execute("DROP TRIGGER fail_\(table)")
    }
}
