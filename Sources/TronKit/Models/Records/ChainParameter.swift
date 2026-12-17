import GRDB

class ChainParameter: Record {
    let key: String
    let value: Int?

    init(key: String, value: Int?) {
        self.key = key
        self.value = value

        super.init()
    }

    override class var databaseTableName: String {
        "chain_parameters"
    }

    enum Columns: String, ColumnExpression, CaseIterable {
        case key
        case value
    }

    required init(row: Row) throws {
        key = try row.required(Columns.key)
        value = try row.optional(Columns.value)

        try super.init(row: row)
    }

    override func encode(to container: inout PersistenceContainer) {
        container[Columns.key] = key
        container[Columns.value] = value
    }
}
