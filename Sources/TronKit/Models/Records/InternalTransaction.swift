import Foundation
import GRDB

public class InternalTransaction: Record {
    public let transactionHash: Data
    public let timestamp: Int
    public let from: Address
    public let to: Address
    public let value: Int
    public let internalTxId: String

    init(transactionHash: Data, timestamp: Int, from: Address, to: Address, value: Int, internalTxId: String) {
        self.transactionHash = transactionHash
        self.timestamp = timestamp
        self.from = from
        self.to = to
        self.value = value
        self.internalTxId = internalTxId

        super.init()
    }

    override public class var databaseTableName: String {
        "internal_transactions"
    }

    enum Columns: String, ColumnExpression, CaseIterable {
        case transactionHash
        case timestamp
        case from
        case to
        case value
        case internalTxId
    }

    required init(row: Row) throws {
        transactionHash = try row.required(Columns.transactionHash)
        timestamp = try row.required(Columns.timestamp)
        from = try row.required(Columns.from)
        to = try row.required(Columns.to)
        // A negative value stored by an older version traps in the app, and throwing would block the whole history
        value = try max(row.required(Columns.value), 0)
        internalTxId = try row.required(Columns.internalTxId)

        try super.init(row: row)
    }

    override public func encode(to container: inout PersistenceContainer) {
        container[Columns.transactionHash] = transactionHash
        container[Columns.timestamp] = timestamp
        container[Columns.from] = from
        container[Columns.to] = to
        container[Columns.value] = value
        container[Columns.internalTxId] = internalTxId
    }
}
