import BigInt
import Foundation
import ObjectMapper

struct AccountInfoResponse: ImmutableMappable {
    let balance: Int
    let trc20: [Address: BigUInt]

    init(balance: Int, trc20: [Address: BigUInt]) {
        self.balance = balance
        self.trc20 = trc20
    }

    init(map: Map) throws {
        // An account without TRX and tokens has only an address. A reply of another form would be stored as zero.
        guard ["address", "balance", "trc20"].contains(where: { map.JSON[$0] != nil }) else {
            throw MapError(key: "address", currentValue: nil, reason: "Not an account")
        }

        balance = try Self.trxBalance(map.JSON["balance"])

        guard let trc20Balances = (map.JSON["trc20"] ?? []) as? [[String: Any]] else {
            throw MapError(key: "trc20", currentValue: nil, reason: "Not an array of balances")
        }

        trc20 = try Self.trc20Balances(trc20Balances.flatMap { $0.map { (contractAddress: $0.key, balance: $0.value) } })
    }

    /// A missing balance is zero. A malformed one throws, because it would be stored as a valid zero.
    static func trxBalance(_ value: Any?) throws -> Int {
        guard let value else {
            return 0
        }

        guard let balance = value as? Int, balance >= 0 else {
            throw MapError(key: "balance", currentValue: value, reason: "Invalid balance")
        }

        return balance
    }

    /// Tokens absent from the result are stored as zero, so a malformed balance throws. A key that is not an address
    /// names no token of the wallet and is skipped.
    static func trc20Balances(_ items: [(contractAddress: String, balance: Any?)]) throws -> [Address: BigUInt] {
        var balances = [Address: BigUInt]()

        for item in items {
            guard let address = try? Address(address: item.contractAddress) else {
                continue
            }

            guard let balance = trc20Balance(item.balance) else {
                throw MapError(key: item.contractAddress, currentValue: item.balance, reason: "Invalid TRC20 balance")
            }

            balances[address] = balance
        }

        return balances
    }

    private static func trc20Balance(_ value: Any?) -> BigUInt? {
        if let string = value as? String {
            return BigUInt(string, radix: 10)
        }

        return (value as? Int).flatMap { BigUInt(exactly: $0) }
    }
}
