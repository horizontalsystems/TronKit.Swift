import BigInt
import Foundation
import GRDB

public class Trc20EventRecord: Record {
    public let transactionHash: Data
    public let type: String
    public let blockTimestamp: Int
    public let contractAddress: Address
    public let from: Address
    public let to: Address
    public let value: BigUInt
    public let tokenName: String
    public let tokenSymbol: String
    public let tokenDecimal: Int

    public init(transactionHash: Data, type: String, blockTimestamp: Int, contractAddress: Address, from: Address, to: Address, value: BigUInt, tokenName: String, tokenSymbol: String, tokenDecimal: Int) {
        self.transactionHash = transactionHash
        self.type = type
        self.blockTimestamp = blockTimestamp
        self.contractAddress = contractAddress
        self.from = from
        self.to = to
        self.value = value
        self.tokenName = tokenName
        self.tokenSymbol = tokenSymbol
        self.tokenDecimal = tokenDecimal

        super.init()
    }

    override public class var databaseTableName: String {
        "events"
    }

    enum Columns: String, ColumnExpression {
        case transactionHash
        case type
        case blockNumber
        case contractAddress
        case from
        case to
        case value
        case tokenName
        case tokenSymbol
        case tokenDecimal
    }

    public required init(row: Row) throws {
        transactionHash = try row.required(Columns.transactionHash)
        type = try row.required(Columns.type)
        blockTimestamp = try row.required(Columns.blockNumber)
        contractAddress = try row.required(Columns.contractAddress)
        from = try row.required(Columns.from)
        to = try row.required(Columns.to)
        value = try row.required(Columns.value)
        tokenName = try row.required(Columns.tokenName)
        tokenSymbol = try row.required(Columns.tokenSymbol)
        // Decimals out of range stored by an older version trap in the app, and throwing would block the whole history
        let decimals: Int = try row.required(Columns.tokenDecimal)
        tokenDecimal = Trc20TransactionResponse.TokenInfo.isValid(decimals: decimals) ? decimals : 0

        try super.init(row: row)
    }

    override public func encode(to container: inout PersistenceContainer) {
        container[Columns.transactionHash] = transactionHash
        container[Columns.type] = type
        container[Columns.blockNumber] = blockTimestamp
        container[Columns.contractAddress] = contractAddress
        container[Columns.from] = from
        container[Columns.to] = to
        container[Columns.value] = value
        container[Columns.tokenName] = tokenName
        container[Columns.tokenSymbol] = tokenSymbol
        container[Columns.tokenDecimal] = tokenDecimal
    }
}
