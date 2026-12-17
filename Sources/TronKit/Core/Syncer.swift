import BigInt
import Combine
import Foundation
import HsExtensions
import HsToolKit

class Syncer {
    /// Mirrors EvmKit (Kit.onUpdate(lastBlockHeight:) → transactionSyncManager.sync()): a new block also triggers the
    /// transaction sync, so history updates while the app is foreground — not only on start/refresh.
    weak var transactionSyncer: TransactionSyncer?

    private let accountInfoManager: AccountInfoManager
    private let chainParameterManager: ChainParameterManager
    private let syncTimer: SyncTimer
    private let rpcApiProvider: IRpcApiProvider
    private let nodeApiProvider: INodeApiProvider
    private let historyProvider: IHistoryProvider?
    private let storage: SyncerStorage
    private let address: Address
    private let gaslessAccount: Bool

    // Guards the state and the fields below. `generation` tells the current run from a cancelled one that is still ending.
    private let lock: NSLock
    private let statePublished: LockedPublished<SyncState>
    private var isActive = false // between `activate` and stop/cancel; no sync starts outside of it
    private var syncTask: AnyTask?
    private var generation = 0
    private var chainParameterTask: Task<Void, Never>?
    private var chainParameterGeneration = 0
    /// Set until the balances are stored. Without it an unchanged height would report `.synced` after a failed account
    /// sync. Initially true: a previous run may have saved the height and ended before the balances.
    private var needsAccountSync = true

    private let lastBlockHeightPublished: LockedPublished<Int>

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

        let lock = NSLock()
        self.lock = lock
        statePublished = LockedPublished(.notSynced(error: Kit.SyncError.notStarted), lock: lock)

        do {
            lastBlockHeightPublished = try LockedPublished(storage.lastBlockHeight() ?? 0)
        } catch {
            logger?.storageError(error, context: "read last block height")
            lastBlockHeightPublished = LockedPublished(0)
        }

        syncTimer.delegate = self
    }

    private func syncChainParameters() {
        lock.lock()
        defer { lock.unlock() }

        guard isActive, chainParameterTask == nil else {
            return
        }

        chainParameterGeneration += 1
        let generation = chainParameterGeneration
        chainParameterTask = Task(priority: .userInitiated) { [weak self, chainParameterManager] in
            try? await chainParameterManager.sync()
            self?.finishChainParameters(generation: generation)
        }
    }

    private func finishChainParameters(generation: Int) {
        lock.lock()
        defer { lock.unlock() }

        if generation == chainParameterGeneration {
            chainParameterTask = nil
        }
    }

    /// Ends the run and frees the slot. Does nothing when the run was cancelled, so it cannot overwrite the state of a newer one.
    private func finish(generation: Int, state: SyncState) {
        lock.lock()

        guard generation == self.generation else {
            lock.unlock()
            return
        }

        let task = syncTask
        syncTask = nil
        statePublished.stage(state)
        lock.unlock()

        statePublished.publishStaged()
        // Releasing `AnyTask` cancels the task, so it is kept until here
        withExtendedLifetime(task) {}
    }

    /// Cancels the current run and frees the slot, so that a new run can start at once
    private func cancelSync(state: SyncState) {
        lock.lock()
        generation += 1
        let task = syncTask
        syncTask = nil
        statePublished.stage(state)
        lock.unlock()

        task?.cancel()
        statePublished.publishStaged()
    }

    /// Cancels the current run and the chain parameters, and lets nothing new start until the next `activate`
    private func deactivate(state: SyncState?) {
        lock.lock()
        isActive = false
        generation += 1
        chainParameterGeneration += 1
        let chainParameterTask = chainParameterTask
        self.chainParameterTask = nil
        let task = syncTask
        syncTask = nil
        if let state {
            statePublished.stage(state)
        }
        lock.unlock()

        chainParameterTask?.cancel()
        task?.cancel()
        statePublished.publishStaged()
    }

    private var isAccountSyncNeeded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return needsAccountSync
    }

    private func requireAccountSync() {
        lock.lock()
        defer { lock.unlock() }
        needsAccountSync = true
    }

    /// Ignored for a cancelled run: the current one may still have to store the balances
    private func accountSyncDone(generation: Int) {
        lock.lock()
        defer { lock.unlock() }

        if generation == self.generation {
            needsAccountSync = false
        }
    }
}

extension Syncer {
    var state: SyncState {
        statePublished.value
    }

    var statePublisher: AnyPublisher<SyncState, Never> {
        statePublished.publisher
    }

    var lastBlockHeight: Int {
        lastBlockHeightPublished.value
    }

    var lastBlockHeightPublisher: AnyPublisher<Int, Never> {
        lastBlockHeightPublished.publisher
    }

    func activate() {
        lock.lock()
        defer { lock.unlock() }
        isActive = true
    }

    func start() {
        activate()
        syncChainParameters()
        syncTimer.start()
    }

    func stop() {
        deactivate(state: .notSynced(error: Kit.SyncError.notStarted))
        syncTimer.stop()
    }

    /// Stops without publishing a state
    func cancel() {
        deactivate(state: nil)
        syncTimer.cancel()
    }

    func refresh() {
        activate()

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
            lock.lock()
            if isActive {
                statePublished.stage(.syncing(progress: nil))
            }
            lock.unlock()

            statePublished.publishStaged()
            // A subscriber may have stopped the kit on `.syncing`; then this does nothing
            sync()
        case let .notReady(error):
            cancelSync(state: .notSynced(error: error))
        }
    }

    func sync() {
        lock.lock()
        defer { lock.unlock() }

        guard isActive, syncTask == nil else {
            return
        }

        generation += 1
        let generation = generation
        syncTask = Task(priority: .userInitiated) { [weak self] in
            await self?.performSync(generation: generation)
        }.erased()
    }

    private func performSync(generation: Int) async {
        do {
            let newLastBlockHeight = try await rpcApiProvider.fetch(rpc: BlockNumberJsonRpc())
            try Task.checkCancellation()

            guard newLastBlockHeight != lastBlockHeight || isAccountSyncNeeded else {
                finish(generation: generation, state: .synced)
                return
            }

            // Set before the height changes, so that no other run sees the new height without it
            requireAccountSync()

            try storage.save(lastBlockHeight: newLastBlockHeight)
            try Task.checkCancellation()
            lastBlockHeightPublished.set(newLastBlockHeight)
            // A subscriber may have stopped the kit
            try Task.checkCancellation()

            transactionSyncer?.sync()

            try await syncAccount()
            accountSyncDone(generation: generation)

            finish(generation: generation, state: .synced)
        } catch {
            finish(generation: generation, state: .failed(error: error))
        }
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
