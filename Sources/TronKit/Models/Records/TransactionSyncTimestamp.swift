import GRDB

class TransactionSyncTimestamp: Record {
    let apiPath: String
    let lastTransactionTimestamp: Int

    init(apiPath: String, lastTransactionTimestamp: Int) {
        self.apiPath = apiPath
        self.lastTransactionTimestamp = lastTransactionTimestamp

        super.init()
    }

    override class var databaseTableName: String {
        "transaction_sync_timestamps"
    }

    enum Columns: String, ColumnExpression, CaseIterable {
        case apiPath
        case lastTransactionTimestamp
    }

    required init(row: Row) throws {
        apiPath = try row.required(Columns.apiPath)
        lastTransactionTimestamp = try row.required(Columns.lastTransactionTimestamp)

        try super.init(row: row)
    }

    override func encode(to container: inout PersistenceContainer) {
        container[Columns.apiPath] = apiPath
        container[Columns.lastTransactionTimestamp] = lastTransactionTimestamp
    }
}
