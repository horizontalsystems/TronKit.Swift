import Foundation
import GRDB

class SyncerStorage {
    /// A reserved row of the timestamp table, present while the initial sync has unprocessed rows
    private static let initialSyncPath = "initial-sync"

    private let dbPool: DatabasePool

    init(databaseDirectoryUrl: URL, databaseFileName: String) throws {
        let databaseURL = databaseDirectoryUrl.appendingPathComponent("\(databaseFileName).sqlite")

        dbPool = try .tronKitPool(path: databaseURL.path)

        try migrator.migrate(dbPool)
    }

    var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("createLastBlockHeight") { db in
            try db.create(table: LastBlockHeight.databaseTableName, body: { t in
                t.column(LastBlockHeight.Columns.primaryKey.name, .text).primaryKey(onConflict: .replace)
                t.column(LastBlockHeight.Columns.height.name, .integer).notNull()
            })
        }

        migrator.registerMigration("createTransactionSyncTimestamps") { db in
            try db.create(table: TransactionSyncTimestamp.databaseTableName) { t in
                t.column(TransactionSyncTimestamp.Columns.apiPath.name, .text).primaryKey(onConflict: .replace)
                t.column(TransactionSyncTimestamp.Columns.lastTransactionTimestamp.name, .integer).notNull()
            }
        }

        migrator.registerMigration("createChainParameter") { db in
            try db.create(table: ChainParameter.databaseTableName) { t in
                t.column(ChainParameter.Columns.key.name, .text).primaryKey(onConflict: .replace)
                t.column(ChainParameter.Columns.value.name, .integer)
            }
        }

        migrator.registerMigration("deleteTransactionSyncTimestamps") { db in
            try TransactionSyncTimestamp.deleteAll(db)
        }

        return migrator
    }
}

extension SyncerStorage {
    func lastBlockHeight() throws -> Int? {
        try dbPool.read { db in
            try LastBlockHeight.fetchOne(db)?.height
        }
    }

    func save(lastBlockHeight: Int) throws {
        try dbPool.write { db in
            let state = try LastBlockHeight.fetchOne(db) ?? LastBlockHeight()
            state.height = lastBlockHeight
            try state.insert(db)
        }
    }

    func lastTransactionTimestamp(apiPath: String) throws -> Int? {
        try dbPool.read { db in
            try TransactionSyncTimestamp.filter(TransactionSyncTimestamp.Columns.apiPath == apiPath).fetchOne(db)?.lastTransactionTimestamp
        }
    }

    /// The cursor hides that the sync is the initial one, so `initial` is stored together with it
    func save(apiPath: String, lastTransactionTimestamp timestamp: Int, initial: Bool) throws {
        try dbPool.write { db in
            if initial {
                try TransactionSyncTimestamp(apiPath: Self.initialSyncPath, lastTransactionTimestamp: 0).insert(db)
            }

            let txSyncTimestamp = TransactionSyncTimestamp(apiPath: apiPath, lastTransactionTimestamp: timestamp)
            try txSyncTimestamp.insert(db)
        }
    }

    func isInitialSyncPending() throws -> Bool {
        try lastTransactionTimestamp(apiPath: Self.initialSyncPath) != nil
    }

    func clearInitialSync() throws {
        try dbPool.write { db in
            _ = try TransactionSyncTimestamp.filter(TransactionSyncTimestamp.Columns.apiPath == Self.initialSyncPath).deleteAll(db)
        }
    }

    func chainParameter(key: String) throws -> Int? {
        try dbPool.read { db in
            try ChainParameter.filter(ChainParameter.Columns.key == key).fetchOne(db)?.value
        }
    }

    func saveChainParameter(key: String, value: Int?) throws {
        try dbPool.write { db in
            let parameter = ChainParameter(key: key, value: value)
            try parameter.insert(db)
        }
    }
}
