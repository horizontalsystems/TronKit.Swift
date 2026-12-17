import BigInt
import Combine
import Foundation
import HsExtensions
import HsToolKit

class AccountInfoManager {
    private let storage: AccountInfoStorage
    private let logger: Logger?

    // Guards the fields below
    private let lock = NSLock()
    private var watchedTokens = Set<Address>()
    private var isAccountActive = true

    // The last values known in this session, returned when a read fails
    private var cachedTrxBalance: BigUInt?
    private var cachedTrc20Balances = [Address: BigUInt]()

    init(storage: AccountInfoStorage, logger: Logger? = nil) {
        self.storage = storage
        self.logger = logger
    }

    private let trxBalanceSubject = PassthroughSubject<BigUInt, Never>()
    private let trc20BalanceSubject = PassthroughSubject<(Address, BigUInt), Never>()
    private let accountActiveSubject = PassthroughSubject<Bool, Never>()

    var trxBalance: BigUInt {
        do {
            let balance = try storage.trxBalance()
            locked { cachedTrxBalance = cachedTrxBalance ?? balance }
            return balance ?? 0
        } catch {
            logger?.storageError(error, context: "read TRX balance")
            return locked { cachedTrxBalance } ?? 0
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

extension AccountInfoManager {
    var accountActive: Bool {
        locked { isAccountActive }
    }

    var trxBalancePublisher: AnyPublisher<BigUInt, Never> {
        trxBalanceSubject.eraseToAnyPublisher()
    }

    func trc20Balance(contractAddress: Address) -> BigUInt {
        do {
            let balance = try storage.trc20Balance(address: contractAddress.base58)
            locked { cachedTrc20Balances[contractAddress] = cachedTrc20Balances[contractAddress] ?? balance }
            return balance ?? 0
        } catch {
            logger?.storageError(error, context: "read TRC20 balance")
            return locked { cachedTrc20Balances[contractAddress] } ?? 0
        }
    }

    func trc20BalancePublisher(contractAddress: Address) -> AnyPublisher<BigUInt, Never> {
        trc20BalanceSubject.filter { $0.0 == contractAddress }.map(\.1).eraseToAnyPublisher()
    }

    var accountActivePublisher: AnyPublisher<Bool, Never> {
        accountActiveSubject.eraseToAnyPublisher()
    }

    /// Full sync via history provider: replaces all TRC20 balances at once.
    /// The response has only non-zero balances, so watched tokens absent from it are stored as 0 to appear in the UI.
    func handle(accountInfoResponse: AccountInfoResponse) throws {
        let trxBalance = BigUInt(accountInfoResponse.balance)
        var trc20Balances = accountInfoResponse.trc20

        for contractAddress in locked({ watchedTokens }) where trc20Balances[contractAddress] == nil {
            trc20Balances[contractAddress] = .zero
        }

        try storage.save(trxBalance: trxBalance, trc20Balances: Dictionary(trc20Balances.map { ($0.key.base58, $0.value) }, uniquingKeysWith: { $1 }))

        locked {
            cachedTrxBalance = trxBalance
            cachedTrc20Balances = trc20Balances
            isAccountActive = true
        }

        accountActiveSubject.send(true)
        trxBalanceSubject.send(trxBalance)
        for (address, value) in trc20Balances {
            trc20BalanceSubject.send((address, value))
        }
    }

    /// RPC sync: updates TRX balance only, does not touch TRC20 balances
    func handle(trxBalance: BigUInt) throws {
        try storage.save(trxBalance: trxBalance)

        locked {
            cachedTrxBalance = trxBalance
            isAccountActive = true
        }

        accountActiveSubject.send(true)
        trxBalanceSubject.send(trxBalance)
    }

    /// RPC sync: updates a single TRC20 balance without clearing others.
    /// Does not touch `accountActive`: a gasless account can hold TRC20 tokens while inactive.
    func handle(trc20Balance: BigUInt, contractAddress: Address) throws {
        try storage.save(trc20Balance: trc20Balance, address: contractAddress.base58)

        locked { cachedTrc20Balances[contractAddress] = trc20Balance }

        trc20BalanceSubject.send((contractAddress, trc20Balance))
    }

    func watchTrc20(contractAddress: Address) {
        _ = locked { watchedTokens.insert(contractAddress) }
    }

    /// All addresses to sync balances for: previously seen (non-zero) + manually watched
    func trc20AddressesToSync() throws -> [Address] {
        let known = try Set(storage.allTrc20Addresses().compactMap { try? Address(address: $0) })
        return Array(known.union(locked { watchedTokens }))
    }

    func handleInactiveAccount() {
        locked { isAccountActive = false }
        accountActiveSubject.send(false)
        trxBalanceSubject.send(BigUInt.zero)
    }
}
