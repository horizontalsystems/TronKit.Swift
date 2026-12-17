import Foundation
import GRDB

class TransactionStorage {
    private let dbPool: DatabasePool

    init(databaseDirectoryUrl: URL, databaseFileName: String) throws {
        let databaseURL = databaseDirectoryUrl.appendingPathComponent("\(databaseFileName).sqlite")

        dbPool = try .tronKitPool(path: databaseURL.path)

        try migrator.migrate(dbPool)
    }

    var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("Create Transaction") { db in
            try db.create(table: Transaction.databaseTableName) { t in
                t.column(Transaction.Columns.hash.name, .text).notNull().primaryKey(onConflict: .replace)
                t.column(Transaction.Columns.timestamp.name, .integer).notNull()
                t.column(Transaction.Columns.isFailed.name, .boolean).notNull()
                t.column(Transaction.Columns.blockNumber.name, .integer)
                t.column(Transaction.Columns.confirmed.name, .boolean)
                t.column(Transaction.Columns.processed.name, .boolean).notNull()
                t.column(Transaction.Columns.fee.name, .integer)
                t.column(Transaction.Columns.netUsage.name, .integer)
                t.column(Transaction.Columns.netFee.name, .integer)
                t.column(Transaction.Columns.energyUsage.name, .integer)
                t.column(Transaction.Columns.energyFee.name, .integer)
                t.column(Transaction.Columns.energyUsageTotal.name, .integer)
                t.column(Transaction.Columns.contractsRaw.name, .text)
            }
        }

        migrator.registerMigration("create InternalTransaction") { db in
            try db.create(table: InternalTransaction.databaseTableName) { t in
                t.column(InternalTransaction.Columns.internalTxId.name, .text).notNull().primaryKey(onConflict: .replace)
                t.column(InternalTransaction.Columns.transactionHash.name, .text).notNull().indexed()
                t.column(InternalTransaction.Columns.timestamp.name, .integer).notNull()
                t.column(InternalTransaction.Columns.from.name, .text).notNull()
                t.column(InternalTransaction.Columns.to.name, .text).notNull()
                t.column(InternalTransaction.Columns.value.name, .integer).notNull()

                t.foreignKey([InternalTransaction.Columns.transactionHash.name], references: Transaction.databaseTableName, columns: [Transaction.Columns.hash.name], onDelete: .cascade, onUpdate: .cascade, deferred: true)
            }
        }

        migrator.registerMigration("create Trc20TransferRecord") { db in
            try db.create(table: Trc20EventRecord.databaseTableName) { t in
                t.column(Trc20EventRecord.Columns.transactionHash.name, .text).notNull().indexed()
                t.column(Trc20EventRecord.Columns.type.name, .text).notNull()
                t.column(Trc20EventRecord.Columns.blockNumber.name, .integer).notNull()
                t.column(Trc20EventRecord.Columns.contractAddress.name, .text).notNull()
                t.column(Trc20EventRecord.Columns.from.name, .text).notNull()
                t.column(Trc20EventRecord.Columns.to.name, .text).notNull()
                t.column(Trc20EventRecord.Columns.value.name, .text).notNull()
                t.column(Trc20EventRecord.Columns.tokenName.name, .text).notNull()
                t.column(Trc20EventRecord.Columns.tokenSymbol.name, .text).notNull()
                t.column(Trc20EventRecord.Columns.tokenDecimal.name, .integer).notNull()

                t.foreignKey([Trc20EventRecord.Columns.transactionHash.name], references: Transaction.databaseTableName, columns: [Transaction.Columns.hash.name], onDelete: .cascade, onUpdate: .cascade, deferred: true)
            }
        }

        migrator.registerMigration("create TransactionTagRecord") { db in
            try db.create(table: TransactionTagRecord.databaseTableName) { t in
                t.column(TransactionTagRecord.Columns.transactionHash.name, .blob).notNull().indexed()
                t.column(TransactionTagRecord.Columns.type.name, .text).notNull()
                t.column(TransactionTagRecord.Columns.protocol.name, .text)
                t.column(TransactionTagRecord.Columns.contractAddress.name, .blob)

                t.foreignKey([TransactionTagRecord.Columns.transactionHash.name], references: Transaction.databaseTableName, columns: [Transaction.Columns.hash.name], onDelete: .cascade, onUpdate: .cascade, deferred: true)
            }
        }

        migrator.registerMigration("add addresses to TransactionTagRecord") { db in
            try Transaction.deleteAll(db)
            try InternalTransaction.deleteAll(db)
            try Trc20EventRecord.deleteAll(db)
            try TransactionTagRecord.deleteAll(db)

            try db.alter(table: TransactionTagRecord.databaseTableName) { t in
                t.add(column: TransactionTagRecord.Columns.addresses.name, .text)
            }
        }

        return migrator
    }
}

extension TransactionStorage {
    func transactionsBefore(tagQueries: [TransactionTagQuery], hash: Data?, descending: Bool, limit: Int?) throws -> [Transaction] {
        try dbPool.read { db in
            var arguments = [DatabaseValueConvertible]()
            var whereConditions = ["\(Transaction.Columns.processed) = 1"]
            let queries = tagQueries.filter { !$0.isEmpty }
            var joinClause = ""

            if !queries.isEmpty {
                let tagConditions = queries
                    .map { (tagQuery: TransactionTagQuery) -> String in
                        var statements = [String]()

                        if let type = tagQuery.type {
                            statements.append("\(TransactionTagRecord.databaseTableName).'\(TransactionTagRecord.Columns.type.name)' = ?")
                            arguments.append(type)
                        }
                        if let `protocol` = tagQuery.protocol {
                            statements.append("\(TransactionTagRecord.databaseTableName).'\(TransactionTagRecord.Columns.protocol.name)' = ?")
                            arguments.append(`protocol`)
                        }
                        if let contractAddress = tagQuery.contractAddress {
                            statements.append("\(TransactionTagRecord.databaseTableName).'\(TransactionTagRecord.Columns.contractAddress.name)' = ?")
                            arguments.append(contractAddress)
                        }
                        if let address = tagQuery.address {
                            statements.append("LOWER(\(TransactionTagRecord.databaseTableName).'\(TransactionTagRecord.Columns.addresses.name)') LIKE ?")
                            arguments.append("%" + address + "%")
                        }

                        return "(\(statements.joined(separator: " AND ")))"
                    }
                    .joined(separator: " OR ")

                whereConditions.append(tagConditions)
                joinClause = "INNER JOIN \(TransactionTagRecord.databaseTableName) ON \(Transaction.databaseTableName).\(Transaction.Columns.hash.name) = \(TransactionTagRecord.databaseTableName).\(TransactionTagRecord.Columns.transactionHash.name)"
            }

            if let fromHash = hash,
               let fromTransaction = try Transaction.filter(Transaction.Columns.hash == fromHash).fetchOne(db)
            {
                let fromCondition = """
                (
                 \(Transaction.Columns.timestamp.name) \(descending ? "<" : ">") ? OR
                     (
                         \(Transaction.databaseTableName).\(Transaction.Columns.timestamp.name) = ? AND
                         \(Transaction.databaseTableName).\(Transaction.Columns.hash.name) \(descending ? "<" : ">") ?
                     )
                )
                """

                arguments.append(fromTransaction.timestamp)
                arguments.append(fromTransaction.timestamp)
                arguments.append(fromTransaction.hash)

                whereConditions.append(fromCondition)
            }

            var limitClause = ""
            if let limit {
                limitClause += "LIMIT \(limit)"
            }

            let orderClause = """
            ORDER BY \(Transaction.databaseTableName).\(Transaction.Columns.timestamp.name) \(descending ? "DESC" : "ASC"),
            \(Transaction.databaseTableName).\(Transaction.Columns.hash.name) \(descending ? "DESC" : "ASC")
            """

            let whereClause = whereConditions.count > 0 ? "WHERE \(whereConditions.joined(separator: " AND "))" : ""

            let sql = """
            SELECT DISTINCT \(Transaction.databaseTableName).*
            FROM \(Transaction.databaseTableName)
            \(joinClause)
            \(whereClause)
            \(orderClause)
            \(limitClause)
            """

            let rows = try Row.fetchAll(db.makeStatement(sql: sql), arguments: StatementArguments(arguments))
            return try rows.map { row -> Transaction in
                try Transaction(row: row)
            }
        }
    }

    func unprocessedTransactions() throws -> [Transaction] {
        try dbPool.read { db in
            try Transaction.filter(Transaction.Columns.processed == false).fetchAll(db)
        }
    }

    func pendingTransactions() throws -> [Transaction] {
        try dbPool.read { db in
            try Transaction
                .filter(Transaction.Columns.confirmed == false)
                .filter(Transaction.Columns.isFailed == false) // failed IS an outcome — not pending
                .fetchAll(db)
        }
    }

    func internalTransactions() throws -> [InternalTransaction] {
        try dbPool.read { db in
            try InternalTransaction.fetchAll(db)
        }
    }

    func internalTransactions(hashes: [Data]) throws -> [InternalTransaction] {
        try dbPool.read { db in
            try InternalTransaction
                .filter(hashes.contains(InternalTransaction.Columns.transactionHash))
                .fetchAll(db)
        }
    }

    func trc20Events() throws -> [Trc20EventRecord] {
        try dbPool.read { db in
            try Trc20EventRecord.fetchAll(db)
        }
    }

    func trc20Events(hashes: [Data]) throws -> [Trc20EventRecord] {
        try dbPool.read { db in
            try Trc20EventRecord
                .filter(hashes.contains(Trc20EventRecord.Columns.transactionHash))
                .fetchAll(db)
        }
    }

    func transaction(hash: Data) throws -> Transaction? {
        try dbPool.read { db in try Self.transaction(hash: hash, db: db) }
    }

    /// Saves one page in one transaction: a stub saved without its transfers could be processed, and the transfers would
    /// never be tagged. A stub does not replace a stored row, unless it confirms an unconfirmed one.
    /// A processed row that gets a new transfer or internal transaction is processed again, to be tagged and announced with it.
    func save(
        stubs: [Transaction] = [], transactions: [Transaction] = [],
        internalTransactions: [InternalTransaction] = [], trc20Transfers: [Trc20EventRecord] = []
    ) throws {
        try dbPool.write { db in
            for stub in stubs {
                guard let existing = try Self.transaction(hash: stub.hash, db: db) else {
                    try stub.save(db)
                    continue
                }

                // Strict-upgrade merge: only when the incoming row confirms a still-unconfirmed existing one
                // (e.g. a synced TRC20 tx confirming a locally-injected pending row). Otherwise keep existing.
                if !existing.confirmed, stub.confirmed {
                    try Self.merge(existing: existing, incoming: stub).save(db)
                }
            }

            var changedHashes = Set<Data>()

            for internalTransaction in internalTransactions {
                // One already stored is replaced, but must not announce its transaction again
                let alreadyExists = try InternalTransaction
                    .filter(InternalTransaction.Columns.internalTxId == internalTransaction.internalTxId)
                    .fetchCount(db) > 0
                if !alreadyExists {
                    changedHashes.insert(internalTransaction.transactionHash)
                }

                try internalTransaction.save(db)
            }

            for (hash, transfers) in Dictionary(grouping: trc20Transfers, by: { $0.transactionHash }) {
                let alreadyExists = try Trc20EventRecord
                    .filter(Trc20EventRecord.Columns.transactionHash == hash)
                    .fetchCount(db) > 0
                if alreadyExists {
                    continue
                }
                for transfer in transfers {
                    try transfer.save(db)
                }
                changedHashes.insert(hash)
            }

            for hash in changedHashes {
                try Transaction
                    .filter(Transaction.Columns.hash == hash)
                    .updateAll(db, [Transaction.Columns.processed.set(to: false)])
            }

            for transaction in transactions {
                try transaction.save(db)
            }
        }
    }

    // The methods below check and write in one transaction, because a sync may confirm the row in between. They return
    // whether the row was written.

    func saveUnlessConfirmed(transaction: Transaction) throws -> Bool {
        try dbPool.write { db in
            if let existing = try Self.transaction(hash: transaction.hash, db: db), existing.confirmed {
                return false
            }

            try transaction.save(db)
            return true
        }
    }

    func saveIfAbsent(transaction: Transaction) throws -> Bool {
        try dbPool.write { db in
            guard try Self.transaction(hash: transaction.hash, db: db) == nil else {
                return false
            }

            try transaction.save(db)
            return true
        }
    }

    /// Rebuilds a pending row as failed and not processed
    func markFailed(hash: Data) throws -> Bool {
        try dbPool.write { db in
            guard let existing = try Self.transaction(hash: hash, db: db), !existing.confirmed, !existing.isFailed else {
                return false
            }

            let failed = Transaction(
                hash: existing.hash,
                timestamp: existing.timestamp,
                isFailed: true,
                blockNumber: existing.blockNumber,
                confirmed: false,
                fee: existing.fee,
                netUsage: existing.netUsage,
                netFee: existing.netFee,
                energyUsage: existing.energyUsage,
                energyFee: existing.energyFee,
                energyUsageTotal: existing.energyUsageTotal,
                contractsRaw: existing.contractsRaw
            )

            try failed.save(db)
            return true
        }
    }

    private static func transaction(hash: Data, db: Database) throws -> Transaction? {
        try Transaction.filter(Transaction.Columns.hash == hash).fetchOne(db)
    }

    /// Fold a confirming incoming row into an existing one. Incoming wins for on-chain facts — including isFailed:
    /// this merge only fires when the incoming row is chain-synced (strict upgrade), so its outcome overrides a
    /// locally-guessed failure (e.g. a deadline-fail on a tx that actually landed). The existing row keeps its
    /// decoration-bearing contract. processed=false so process() re-emits the now-confirmed row.
    static func merge(existing: Transaction, incoming: Transaction) -> Transaction {
        Transaction(
            hash: existing.hash,
            timestamp: incoming.timestamp,
            isFailed: incoming.isFailed,
            blockNumber: incoming.blockNumber ?? existing.blockNumber,
            confirmed: existing.confirmed || incoming.confirmed,
            fee: incoming.fee ?? existing.fee,
            netUsage: incoming.netUsage ?? existing.netUsage,
            netFee: incoming.netFee ?? existing.netFee,
            energyUsage: incoming.energyUsage ?? existing.energyUsage,
            energyFee: incoming.energyFee ?? existing.energyFee,
            energyUsageTotal: incoming.energyUsageTotal ?? existing.energyUsageTotal,
            contractsRaw: existing.contractsRaw ?? incoming.contractsRaw
        )
    }

    /// Saves the tags and marks the transactions processed in one transaction. A row confirmed or failed since it was read
    /// is left out, so that its newer version is processed next, and so is one processed by an overlapping call. Returns the hashes of the processed ones.
    func saveProcessed(_ items: [(transaction: Transaction, tags: [TransactionTagRecord])]) throws -> Set<Data> {
        try dbPool.write { db in
            var hashes = Set<Data>()

            for item in items {
                // `confirmed` is a nullable column, read as false
                let count = try Transaction
                    .filter(Transaction.Columns.hash == item.transaction.hash)
                    .filter((Transaction.Columns.confirmed ?? false) == item.transaction.confirmed)
                    .filter(Transaction.Columns.isFailed == item.transaction.isFailed)
                    .filter(Transaction.Columns.processed == false)
                    .updateAll(db, [Transaction.Columns.processed.set(to: true)])

                guard count > 0 else {
                    continue
                }

                for tag in item.tags {
                    try tag.save(db)
                }

                hashes.insert(item.transaction.hash)
            }

            return hashes
        }
    }

    func tagTokens() throws -> [TagToken] {
        try dbPool.read { db in
            let request = TransactionTagRecord
                .filter(TransactionTagRecord.Columns.protocol != nil)
                .select(TransactionTagRecord.Columns.protocol, TransactionTagRecord.Columns.contractAddress)
                .distinct()
            let rows = try Row.fetchAll(db, request)

            return try rows.compactMap { row in
                // A protocol written by a newer build is skipped, so that it does not lose the whole list
                guard let tagProtocol = TransactionTag.TagProtocol.fromDatabaseValue(row[0]) else {
                    return nil
                }

                return try TagToken(protocol: tagProtocol, contractAddress: row.optional(TransactionTagRecord.Columns.contractAddress))
            }
        }
    }
}
