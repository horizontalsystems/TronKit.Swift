import Foundation
import HsExtensions

class TransactionSyncer {
    private static let maxTransactionCount = 1000
    private static let maxClockSkew = 24 * 60 * 60 * 1000
    private static let trc20Path = "trc20"
    private static let transactionsPath = "transactions"

    private var tasks = Set<AnyTask>()

    private let historyProvider: IHistoryProvider
    private let transactionManager: TransactionManager
    private let storage: SyncerStorage
    private let address: Address
    private var syncing = false
    /// Kept until a run processes its rows: after a failed run the cursors are already set, and a retry would announce a
    /// restored history as new transactions
    private var pendingInitial = false

    @DistinctPublished private(set) var state: SyncState = .notSynced(error: Kit.SyncError.notStarted)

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
    }

    private func set(state: SyncState) {
        if case .syncing = state {} else {
            syncing = false
        }

        self.state = state
    }
}

extension TransactionSyncer {
    func sync() {
        Task(priority: .userInitiated) { [weak self] in
            do {
                guard let syncer = self, !syncer.syncing else { return }
                syncer.syncing = true
                syncer.state = .syncing(progress: nil)

                try await syncer.syncTransactions()

                syncer.set(state: .synced)
            } catch {
                self?.set(state: .notSynced(error: error))
            }
        }.store(in: &tasks)
    }

    private func syncTransactions() async throws {
        let lastTrc20Timestamp = try storage.lastTransactionTimestamp(apiPath: Self.trc20Path) ?? 0
        let lastTxTimestamp = try storage.lastTransactionTimestamp(apiPath: Self.transactionsPath) ?? 0

        // Set before the first cursor is saved, because a failure later in the run leaves the cursors set
        pendingInitial = pendingInitial || lastTxTimestamp == 0 || lastTrc20Timestamp == 0
        let initial = pendingInitial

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
        pendingInitial = false
    }

    private func saveCursor(apiPath: String, timestamps: [Int]) throws {
        guard let timestamp = Self.cursor(timestamps: timestamps, now: Int(Date().timeIntervalSince1970 * 1000)) else {
            return
        }

        try storage.save(apiPath: apiPath, lastTransactionTimestamp: timestamp)
    }

    func stop() {
        tasks = Set()
        set(state: .notSynced(error: Kit.SyncError.notStarted))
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
