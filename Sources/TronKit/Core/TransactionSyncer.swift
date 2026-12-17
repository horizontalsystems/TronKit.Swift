import Combine
import Foundation
import HsExtensions

class TransactionSyncer {
    private static let maxTransactionCount = 1000
    private static let maxClockSkew = 24 * 60 * 60 * 1000
    private static let trc20Path = "trc20"
    private static let transactionsPath = "transactions"

    private let historyProvider: IHistoryProvider
    private let transactionManager: TransactionManager
    private let storage: SyncerStorage
    private let address: Address

    // Guards the state and the fields below. `generation` tells the current run from a cancelled one that is still ending.
    private let lock: NSLock
    private let statePublished: LockedPublished<SyncState>
    private var syncTask: AnyTask?
    private var generation = 0
    /// Kept until a run processes its rows: after a failed run the cursors are already set, and a retry would announce a
    /// restored history as new transactions
    private var pendingInitial = false

    init(
        historyProvider: IHistoryProvider,
        transactionManager: TransactionManager,
        storage: SyncerStorage,
        address: Address
    ) {
        self.historyProvider = historyProvider
        self.transactionManager = transactionManager
        self.storage = storage
        self.address = address

        let lock = NSLock()
        self.lock = lock
        statePublished = LockedPublished(.notSynced(error: Kit.SyncError.notStarted), lock: lock)
    }

    private func begin(generation: Int) {
        lock.lock()
        if generation == self.generation {
            statePublished.stage(.syncing(progress: nil))
        }
        lock.unlock()

        statePublished.publishStaged()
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
    private func cancelSync(state: SyncState?) {
        lock.lock()
        generation += 1
        let task = syncTask
        syncTask = nil
        if let state {
            statePublished.stage(state)
        }
        lock.unlock()

        task?.cancel()
        statePublished.publishStaged()
    }

    private func updatePendingInitial(isInitial: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pendingInitial = pendingInitial || isInitial
        return pendingInitial
    }

    /// Ignored for a cancelled run: the current one may still have to process its rows
    private func clearPendingInitial(generation: Int) {
        lock.lock()
        defer { lock.unlock() }

        if generation == self.generation {
            pendingInitial = false
        }
    }
}

extension TransactionSyncer {
    var state: SyncState {
        statePublished.value
    }

    var statePublisher: AnyPublisher<SyncState, Never> {
        statePublished.publisher
    }

    func sync() {
        lock.lock()
        defer { lock.unlock() }

        guard syncTask == nil else {
            return
        }

        generation += 1
        let generation = generation
        syncTask = Task(priority: .userInitiated) { [weak self] in
            await self?.performSync(generation: generation)
        }.erased()
    }

    private func performSync(generation: Int) async {
        begin(generation: generation)

        do {
            try await syncTransactions(generation: generation)
            finish(generation: generation, state: .synced)
        } catch {
            finish(generation: generation, state: .notSynced(error: error))
        }
    }

    private func syncTransactions(generation: Int) async throws {
        let lastTrc20Timestamp = try storage.lastTransactionTimestamp(apiPath: Self.trc20Path) ?? 0
        let lastTxTimestamp = try storage.lastTransactionTimestamp(apiPath: Self.transactionsPath) ?? 0

        // Set before the first cursor is saved, because a failure later in the run leaves the cursors set
        let initial = updatePendingInitial(isInitial: lastTxTimestamp == 0 || lastTrc20Timestamp == 0)

        // Fetch TRC20 transfers
        var totalFetched = 0
        var cursor: String? = nil

        repeat {
            let (transactions, nextCursor) = try await historyProvider.fetchTrc20Transactions(
                address: address.base58,
                minTimestamp: Self.minTimestamp(after: lastTrc20Timestamp),
                cursor: cursor
            )
            try Task.checkCancellation()

            if !transactions.isEmpty {
                try transactionManager.save(trc20TransferResponses: transactions)
                try saveCursor(apiPath: Self.trc20Path, timestamps: transactions.map(\.blockTimestamp))
            }

            totalFetched += transactions.count
            cursor = nextCursor
        } while cursor != nil && totalFetched < Self.maxTransactionCount

        // Fetch regular transactions (separate cap)
        totalFetched = 0
        cursor = nil

        repeat {
            let (transactions, nextCursor) = try await historyProvider.fetchTransactions(
                address: address.base58,
                minTimestamp: Self.minTimestamp(after: lastTxTimestamp),
                cursor: cursor
            )
            try Task.checkCancellation()

            if !transactions.isEmpty {
                try transactionManager.save(transactionResponses: transactions)
                try saveCursor(apiPath: Self.transactionsPath, timestamps: transactions.map(\.blockTimestamp))
            }

            totalFetched += transactions.count
            cursor = nextCursor
        } while cursor != nil && totalFetched < Self.maxTransactionCount

        try transactionManager.process(initial: initial)
        clearPendingInitial(generation: generation)
    }

    private func saveCursor(apiPath: String, timestamps: [Int]) throws {
        guard let timestamp = Self.cursor(timestamps: timestamps, now: Int(Date().timeIntervalSince1970 * 1000)) else {
            return
        }

        try storage.save(apiPath: apiPath, lastTransactionTimestamp: timestamp)
    }

    func stop() {
        cancelSync(state: .notSynced(error: Kit.SyncError.notStarted))
    }

    /// Stops without publishing a state
    func cancel() {
        cancelSync(state: nil)
    }
}

extension TransactionSyncer {
    /// Saturating start of the next request
    static func minTimestamp(after cursor: Int) -> Int {
        cursor == .max ? cursor : cursor + 1
    }

    /// The last timestamp in 0 ... now + 1 day; nil when the page has none. A value outside the range comes from a
    /// malformed reply, and as a cursor it would stop the history for good.
    static func cursor(timestamps: [Int], now: Int) -> Int? {
        timestamps.last { $0 >= 0 && $0 <= now + maxClockSkew }
    }
}
