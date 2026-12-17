import Combine
import Foundation
import HsExtensions

class TransactionSyncer {
    private static let maxTransactionCount = 1000
    // Only parsed items count toward the cap above, so a server sending full pages of unparseable ones needs its own end
    static let maxPageCount = 50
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
    private var isActive = false // between `activate` and stop/cancel; no sync starts outside of it
    private var syncTask: AnyTask?
    private var generation = 0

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

    /// Cancels the current run and lets no new one start until the next `activate`
    private func deactivate(state: SyncState?) {
        lock.lock()
        isActive = false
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

    private func isCurrent(generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == self.generation
    }
}

extension TransactionSyncer {
    var state: SyncState {
        statePublished.value
    }

    var statePublisher: AnyPublisher<SyncState, Never> {
        statePublished.publisher
    }

    /// Separate from `sync`, so that a stop made in between, also from a subscriber, is respected
    func activate() {
        lock.lock()
        defer { lock.unlock() }
        isActive = true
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
        begin(generation: generation)

        do {
            try await syncTransactions(generation: generation)
            finish(generation: generation, state: .synced)
        } catch {
            finish(generation: generation, state: .failed(error: error))
        }
    }

    private func syncTransactions(generation: Int) async throws {
        let lastTrc20Timestamp = try storage.lastTransactionTimestamp(apiPath: Self.trc20Path) ?? 0
        let lastTxTimestamp = try storage.lastTransactionTimestamp(apiPath: Self.transactionsPath) ?? 0

        // A run that failed after saving a cursor leaves the mark, so that a retry, also by another kit on the same files,
        // does not announce a restored history as new transactions
        let initial = try lastTxTimestamp == 0 || lastTrc20Timestamp == 0 || storage.isInitialSyncPending()

        // Fetch TRC20 transfers
        var totalFetched = 0
        var pageCount = 0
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
                try saveCursor(apiPath: Self.trc20Path, timestamps: transactions.map(\.blockTimestamp), initial: initial)
            }

            totalFetched += transactions.count
            pageCount += 1
            cursor = nextCursor == cursor ? nil : nextCursor // a repeated cursor leads to the same page
        } while cursor != nil && totalFetched < Self.maxTransactionCount && pageCount < Self.maxPageCount

        // Fetch regular transactions (separate cap)
        totalFetched = 0
        pageCount = 0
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
                try saveCursor(apiPath: Self.transactionsPath, timestamps: transactions.map(\.blockTimestamp), initial: initial)
            }

            totalFetched += transactions.count
            pageCount += 1
            cursor = nextCursor == cursor ? nil : nextCursor // a repeated cursor leads to the same page
        } while cursor != nil && totalFetched < Self.maxTransactionCount && pageCount < Self.maxPageCount

        try transactionManager.process(initial: initial)

        // A cancelled run leaves the mark to the current one, which may still have to process its rows
        if initial, isCurrent(generation: generation) {
            try storage.clearInitialSync()
        }
    }

    private func saveCursor(apiPath: String, timestamps: [Int], initial: Bool) throws {
        guard let timestamp = Self.cursor(timestamps: timestamps, now: Int(Date().timeIntervalSince1970 * 1000)) else {
            return
        }

        try storage.save(apiPath: apiPath, lastTransactionTimestamp: timestamp, initial: initial)
    }

    func stop() {
        deactivate(state: .notSynced(error: Kit.SyncError.notStarted))
    }

    /// Stops without publishing a state
    func cancel() {
        deactivate(state: nil)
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
