import BigInt
import HsExtensions
import HsToolKit

class Syncer {
    /// Mirrors EvmKit (Kit.onUpdate(lastBlockHeight:) → transactionSyncManager.sync()): a new block also triggers the
    /// transaction sync, so history updates while the app is foreground — not only on start/refresh.
    weak var transactionSyncer: TransactionSyncer?

    private var tasks = Set<AnyTask>()

    private let accountInfoManager: AccountInfoManager
    private let chainParameterManager: ChainParameterManager
    private let syncTimer: SyncTimer
    private let rpcApiProvider: IRpcApiProvider
    private let nodeApiProvider: INodeApiProvider
    private let historyProvider: IHistoryProvider?
    private let storage: SyncerStorage
    private let address: Address
    private let gaslessAccount: Bool
    private var syncing = false
    /// Set until the balances are stored. Without it an unchanged height would report `.synced` after a failed account
    /// sync. Initially true: a previous run may have saved the height and ended before the balances.
    private var needsAccountSync = true

    @DistinctPublished private(set) var state: SyncState = .notSynced(error: Kit.SyncError.notStarted)
    @DistinctPublished private(set) var lastBlockHeight: Int = 0

    init(
        accountInfoManager: AccountInfoManager,
        chainParameterManager: ChainParameterManager,
        syncTimer: SyncTimer,
        rpcApiProvider: IRpcApiProvider,
        nodeApiProvider: INodeApiProvider,
        historyProvider: IHistoryProvider?,
        storage: SyncerStorage,
        address: Address,
        gaslessAccount: Bool,
        logger: Logger? = nil
    ) {
        self.accountInfoManager = accountInfoManager
        self.chainParameterManager = chainParameterManager
        self.syncTimer = syncTimer
        self.rpcApiProvider = rpcApiProvider
        self.nodeApiProvider = nodeApiProvider
        self.historyProvider = historyProvider
        self.storage = storage
        self.address = address
        self.gaslessAccount = gaslessAccount

        syncTimer.delegate = self

        do {
            lastBlockHeight = try storage.lastBlockHeight() ?? 0
        } catch {
            logger?.storageError(error, context: "read last block height")
        }
    }

    private func syncChainParameters() {
        Task(priority: .userInitiated) { [chainParameterManager] in
            try await chainParameterManager.sync()
        }
    }

    private func set(state: SyncState) {
        if case .syncing = state {} else {
            syncing = false
        }

        self.state = state
    }
}

extension Syncer {
    func start() {
        syncChainParameters()
        syncTimer.start()
    }

    func stop() {
        syncTimer.stop()
    }

    func refresh() {
        switch syncTimer.state {
        case .ready: sync()
        case .notReady: syncTimer.start()
        }
    }
}

extension Syncer: ISyncTimerDelegate {
    func didUpdate(state: SyncTimer.State) {
        switch state {
        case .ready:
            set(state: .syncing(progress: nil))
            sync()
        case let .notReady(error):
            tasks = Set()
            set(state: .notSynced(error: error))
        }
    }

    func sync() {
        Task(priority: .userInitiated) { [weak self, rpcApiProvider, storage] in
            do {
                guard let syncer = self, !syncer.syncing else { return }
                syncer.syncing = true

                let newLastBlockHeight = try await rpcApiProvider.fetch(rpc: BlockNumberJsonRpc())
                try Task.checkCancellation()

                guard newLastBlockHeight != syncer.lastBlockHeight || syncer.needsAccountSync else {
                    syncer.set(state: .synced)
                    return
                }

                try storage.save(lastBlockHeight: newLastBlockHeight)
                syncer.lastBlockHeight = newLastBlockHeight

                syncer.transactionSyncer?.sync()

                syncer.needsAccountSync = true
                try await syncer.syncAccount()
                syncer.needsAccountSync = false

                syncer.set(state: .synced)
            } catch {
                self?.set(state: .notSynced(error: error))
            }
        }.store(in: &tasks)
    }

    /// Fetch TRX + all TRC20 balances via history provider (single call), falling back to RPC when the fetch fails.
    /// A storage error is thrown, not answered by the fallback.
    private func syncAccount() async throws {
        guard let historyProvider else {
            return try await syncAccountViaRpc()
        }

        let response: AccountInfoResponse

        do {
            response = try await historyProvider.fetchAccountInfo(address: address.base58)
        } catch TronGridProvider.RequestError.failedToFetchAccountInfo {
            try Task.checkCancellation()
            accountInfoManager.handleInactiveAccount()
            // Gasless accounts may receive TRC20 before the account is created on-chain.
            // History endpoint refused, fall back to direct balanceOf RPC for watched tokens.
            if gaslessAccount {
                try await syncWatchedTrc20BalancesViaRpc()
            }
            return
        } catch {
            try Task.checkCancellation()
            return try await syncAccountViaRpc()
        }

        try Task.checkCancellation()
        try accountInfoManager.handle(accountInfoResponse: response)
    }

    /// Fetch TRX balance via node API + TRC20 balances via balanceOf RPC calls.
    /// Covers both previously seen tokens and manually watched tokens.
    private func syncAccountViaRpc() async throws {
        let account = try await nodeApiProvider.fetchAccount(address: address.base58)
        try Task.checkCancellation()

        if let account {
            try accountInfoManager.handle(trxBalance: account.balance)
        } else {
            accountInfoManager.handleInactiveAccount()
            // Gasless accounts may have TRC20 balances even when the native account is missing.
            if !gaslessAccount {
                return
            }
        }

        try await syncWatchedTrc20BalancesViaRpc()
    }

    private func syncWatchedTrc20BalancesViaRpc() async throws {
        for contractAddress in try accountInfoManager.trc20AddressesToSync() {
            let methodData = BalanceOfMethod(owner: address).encodedABI()
            let callRpc = CallJsonRpc(contractAddress: contractAddress, data: methodData)

            let response = try? await rpcApiProvider.fetch(rpc: callRpc)
            try Task.checkCancellation()

            if let response, response.count >= 32 {
                try accountInfoManager.handle(trc20Balance: BigUInt(response[0 ... 31]), contractAddress: contractAddress)
            }
        }
    }
}
