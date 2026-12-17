import BigInt
import Foundation
import GRDB

class AccountInfoStorage {
    private let dbPool: DatabasePool

    init(databaseDirectoryUrl: URL, databaseFileName: String) throws {
        let databaseURL = databaseDirectoryUrl.appendingPathComponent("\(databaseFileName).sqlite")

        dbPool = try .tronKitPool(path: databaseURL.path)

        try migrator.migrate(dbPool)
    }

    var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("createBalances") { db in
            try db.create(table: Balance.databaseTableName, body: { t in
                t.column(Balance.Columns.id.name, .text).notNull().primaryKey(onConflict: .replace)
                t.column(Balance.Columns.balance.name, .text).notNull()
            })
        }

        return migrator
    }

    private var trxId = "TRX"
    private func trc10Id(name: String) -> String {
        "trc10/\(name)"
    }

    private func trc20Id(contractAddress: String) -> String {
        "trc20/\(contractAddress)"
    }
}

extension AccountInfoStorage {
    func trxBalance() throws -> BigUInt? {
        try dbPool.read { db in
            try Balance.filter(Balance.Columns.id == trxId).fetchOne(db)?.balance
        }
    }

    func trc20Balance(address: String) throws -> BigUInt? {
        try dbPool.read { db in
            try Balance.filter(Balance.Columns.id == trc20Id(contractAddress: address)).fetchOne(db)?.balance
        }
    }

    func save(trxBalance: BigUInt) throws {
        try dbPool.write { db in
            let balance = Balance(id: trxId, balance: trxBalance)
            try balance.insert(db)
        }
    }

    func save(trc20Balance: BigUInt, address: String) throws {
        try dbPool.write { db in
            let balance = Balance(id: trc20Id(contractAddress: address), balance: trc20Balance)
            try balance.insert(db)
        }
    }

    /// Replaces all balances in one transaction
    func save(trxBalance: BigUInt, trc20Balances: [String: BigUInt]) throws {
        try dbPool.write { db in
            try Balance.deleteAll(db)
            try Balance(id: trxId, balance: trxBalance).insert(db)

            for (address, balance) in trc20Balances {
                try Balance(id: trc20Id(contractAddress: address), balance: balance).insert(db)
            }
        }
    }

    func allTrc20Addresses() throws -> [String] {
        let prefix = "trc20/"
        // Only the ids: a corrupt balance must not block the sync that overwrites it
        let rows = try dbPool.read { db in
            try Row.fetchAll(db, Balance.filter(Balance.Columns.id != trxId).select(Balance.Columns.id))
        }

        return rows.compactMap { row in
            guard let id = String.fromDatabaseValue(row[0]), id.hasPrefix(prefix) else { return nil }
            return String(id.dropFirst(prefix.count))
        }
    }
}
