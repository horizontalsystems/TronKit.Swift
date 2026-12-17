import BigInt
import Foundation
import ObjectMapper

struct Trc20TransactionResponse: ImmutableMappable {
    let transactionId: Data
    let tokenInfo: TokenInfo
    let blockTimestamp: Int
    let from: Address
    let to: Address
    let type: String
    let value: BigUInt

    init(map: Map) throws {
        transactionId = try map.value("transaction_id", using: HexDataTransform())
        tokenInfo = try map.value("token_info")
        blockTimestamp = try map.value("block_timestamp")
        from = try map.value("from", using: StringAddressTransform())
        to = try map.value("to", using: StringAddressTransform())
        type = try map.value("type")
        value = try map.value("value", using: StringBigUIntTransform())
    }

    init(transactionId: Data, blockTimestamp: Int, from: Address, to: Address, type: String, value: BigUInt, tokenInfo: TokenInfo) {
        self.transactionId = transactionId
        self.blockTimestamp = blockTimestamp
        self.from = from
        self.to = to
        self.type = type
        self.value = value
        self.tokenInfo = tokenInfo
    }
}

extension Trc20TransactionResponse {
    struct TokenInfo: ImmutableMappable {
        let symbol: String
        let address: Address
        let decimals: Int
        let name: String

        static func isValid(decimals: Int) -> Bool {
            (0 ... 255).contains(decimals)
        }

        init(map: Map) throws {
            symbol = try map.value("symbol")
            address = try map.value("address", using: StringAddressTransform())
            decimals = try map.value("decimals")

            guard Self.isValid(decimals: decimals) else {
                throw MapError(key: "decimals", currentValue: decimals, reason: "Out of range")
            }

            name = try map.value("name")
        }

        init(symbol: String, address: Address, decimals: Int, name: String) {
            self.symbol = symbol
            self.address = address
            self.decimals = decimals
            self.name = name
        }
    }
}
