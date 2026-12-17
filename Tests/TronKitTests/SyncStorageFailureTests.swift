import BigInt
import Combine
import Foundation
import HsToolKit
@testable import TronKit
import XCTest

final class SyncStorageFailureTests: XCTestCase {
    private static let timestamp = 1_700_000_000_000

    private var cancellables = Set<AnyCancellable>()

    // MARK: - Transactions

    func testFailedTransactionSaveKeepsCursorAndIsRetried() throws {
        let context = try TransactionContext()
        try context.database.rejectInserts(table: "transactions")

        XCTAssertTrue(sync(context.syncer).notSynced)
        XCTAssertNil(try context.syncerStorage.lastTransactionTimestamp(apiPath: "trc20"))

        try context.database.allowInserts(table: "transactions")

        XCTAssertTrue(sync(context.syncer).synced)
        XCTAssertEqual(try context.syncerStorage.lastTransactionTimestamp(apiPath: "trc20"), Self.timestamp)
        XCTAssertEqual(try context.syncerStorage.lastTransactionTimestamp(apiPath: "transactions"), Self.timestamp)
        XCTAssertNotNil(try context.transactionStorage.transaction(hash: FakeHistoryProvider.trc20Hash))
        XCTAssertNotNil(try context.transactionStorage.transaction(hash: FakeHistoryProvider.transactionHash))
    }

    func testFailedProcessingPublishesNothingAndRetryKeepsInitialFlag() throws {
        let context = try TransactionContext()
        var published = [(hashes: Set<Data>, initial: Bool)]()
        context.transactionManager.fullTransactionsPublisher
            .sink { published.append((hashes: Set($0.map(\.transaction.hash)), initial: $1)) }
            .store(in: &cancellables)
        try context.database.rejectInserts(table: "transactionTag")

        XCTAssertTrue(sync(context.syncer).notSynced)
        XCTAssertTrue(published.isEmpty)
        XCTAssertEqual(try context.syncerStorage.lastTransactionTimestamp(apiPath: "transactions"), Self.timestamp)

        try context.database.allowInserts(table: "transactionTag")

        XCTAssertTrue(sync(context.syncer).synced)
        XCTAssertEqual(published.count, 1)
        XCTAssertEqual(published.first?.hashes, [FakeHistoryProvider.trc20Hash, FakeHistoryProvider.transactionHash])
        XCTAssertEqual(published.first?.initial, true)
    }

    func testInitialFlagIsKeptByASecondSyncerOnTheSameFiles() throws {
        let context = try TransactionContext()
        try context.database.rejectInserts(table: "transactionTag")
        XCTAssertTrue(sync(context.syncer).notSynced)
        try context.database.allowInserts(table: "transactionTag")

        let second = try TransactionContext(database: context.database, syncerDatabase: context.syncerDatabase)
        var published = [Bool]()
        second.transactionManager.fullTransactionsPublisher.sink { published.append($1) }.store(in: &cancellables)

        XCTAssertTrue(sync(second.syncer).synced)
        XCTAssertEqual(published, [true])
        XCTAssertFalse(try second.syncerStorage.isInitialSyncPending())
    }

    /// The send must neither process the rows of the failed page nor announce them
    func testFailedPageSaveFollowedBySendAndRetry() throws {
        let context = try TransactionContext()
        let sentHash = Data([0xA3])
        var published = [(hashes: Set<Data>, initial: Bool)]()
        context.transactionManager.fullTransactionsPublisher
            .sink { published.append((hashes: Set($0.map(\.transaction.hash)), initial: $1)) }
            .store(in: &cancellables)
        try context.database.rejectInserts(table: "events")

        XCTAssertTrue(sync(context.syncer).notSynced)
        XCTAssertNil(try context.transactionStorage.transaction(hash: FakeHistoryProvider.trc20Hash))

        try context.transactionManager.handle(newTransaction: .fake(hash: sentHash, timestamp: Self.timestamp))
        try context.database.allowInserts(table: "events")

        XCTAssertTrue(sync(context.syncer).synced)
        XCTAssertEqual(published.map(\.hashes), [[sentHash], [FakeHistoryProvider.trc20Hash, FakeHistoryProvider.transactionHash]])
        XCTAssertEqual(published.map(\.initial), [false, true])

        let incoming = try context.transactionManager.loadFullTransactions(
            tagQueries: [TransactionTagQuery(type: .incoming, protocol: .eip20, address: nil)], hash: nil, descending: true, limit: nil
        )
        XCTAssertEqual(incoming.map(\.transaction.hash), [FakeHistoryProvider.trc20Hash])
    }

    func testRepeatedCursorEndsPaging() throws {
        try assertPagingEnds(pageCount: 2) { _ in "cursor" }
    }

    func testEverChangingCursorsOfUnparseablePagesEndPaging() throws {
        try assertPagingEnds(pageCount: TransactionSyncer.maxPageCount) { "cursor-\($0)" }
    }

    func testTransferArrivingAfterItsTransactionWasProcessedIsTaggedAndPublishedOnce() throws {
        let context = try TransactionContext()
        let manager = context.transactionManager
        let transfer = try FakeHistoryProvider(timestamp: Self.timestamp).transfer
        var published = [[Data]]()
        manager.fullTransactionsPublisher.sink { published.append($0.0.map(\.transaction.hash)) }.store(in: &cancellables)

        func incoming(_ tagProtocol: TransactionTag.TagProtocol) throws -> [Data] {
            try manager.loadFullTransactions(
                tagQueries: [TransactionTagQuery(type: .incoming, protocol: tagProtocol, address: nil)], hash: nil, descending: true, limit: nil
            ).map(\.transaction.hash)
        }

        try manager.save(transactionResponses: [.fake(hash: transfer.transactionId, timestamp: Self.timestamp)])
        try manager.process(initial: false)
        XCTAssertEqual(published.count, 1)
        XCTAssertEqual(try incoming(.eip20), [])

        // The second pass is a refetch
        for _ in 0 ..< 2 {
            try manager.save(trc20TransferResponses: [transfer])
            try manager.process(initial: false)
            XCTAssertEqual(published.count, 2)
            XCTAssertEqual(try incoming(.eip20), [transfer.transactionId])
        }

        let internalTransaction = try InternalTransactionResponse(JSON: [
            "internal_tx_id": "internal", "tx_id": transfer.transactionId.hs.hex, "block_timestamp": Self.timestamp,
            "from_address": transfer.from.hex, "to_address": transfer.to.hex,
            "data": ["note": "", "rejected": false, "call_value": ["_": 1]] as [String: Any],
        ])

        for _ in 0 ..< 2 {
            try manager.save(transactionResponses: [internalTransaction])
            try manager.process(initial: false)
            XCTAssertEqual(published.count, 3)
            XCTAssertEqual(try incoming(.native), [transfer.transactionId])
            // Its tag is stored twice now
            XCTAssertEqual(try incoming(.eip20), [transfer.transactionId])
        }

        XCTAssertEqual(published, Array(repeating: [transfer.transactionId], count: 3))
    }

    // MARK: - Balances

    func testFailedBalanceSavePublishesNothingAndIsRetriedAtTheSameHeight() throws {
        let address = try FakeHistoryProvider.userAddress()
        let accountDatabase = try TestDatabase()
        let syncerDatabase = try TestDatabase()
        let accountInfoStorage = try AccountInfoStorage(databaseDirectoryUrl: accountDatabase.directory, databaseFileName: accountDatabase.fileName)
        let syncerStorage = try SyncerStorage(databaseDirectoryUrl: syncerDatabase.directory, databaseFileName: syncerDatabase.fileName)
        let accountInfoManager = AccountInfoManager(storage: accountInfoStorage)
        let nodeProvider = FakeNodeProvider()
        let syncer = try Syncer(
            accountInfoManager: accountInfoManager,
            chainParameterManager: ChainParameterManager(nodeApiProvider: nodeProvider, storage: syncerStorage),
            syncTimer: SyncTimer(reachabilityManager: ReachabilityManager(), syncInterval: 30),
            rpcApiProvider: nodeProvider,
            nodeApiProvider: nodeProvider,
            historyProvider: FakeHistoryProvider(timestamp: Self.timestamp),
            storage: syncerStorage,
            address: address,
            gaslessAccount: false
        )

        var balances = [BigUInt]()
        accountInfoManager.trxBalancePublisher.sink { balances.append($0) }.store(in: &cancellables)
        try accountInfoStorage.save(trxBalance: 5)
        try accountDatabase.rejectInserts(table: "balances")

        XCTAssertTrue(sync(syncer).notSynced)
        XCTAssertTrue(balances.isEmpty)
        XCTAssertEqual(accountInfoManager.trxBalance, 5)

        try accountDatabase.allowInserts(table: "balances")

        XCTAssertTrue(sync(syncer).synced)
        XCTAssertEqual(balances, [FakeHistoryProvider.balance])
        XCTAssertEqual(accountInfoManager.trxBalance, FakeHistoryProvider.balance)
    }

    // MARK: - helpers

    /// Both lists end after `pageCount` pages, and the run goes on to process the one transaction received
    private func assertPagingEnds(pageCount: Int, nextCursor: @escaping (Int) -> String, line: UInt = #line) throws {
        let provider = UnparseablePagesProvider(timestamp: Self.timestamp, nextCursor: nextCursor)
        let context = try TransactionContext(historyProvider: provider)
        var published = [Data]()
        context.transactionManager.fullTransactionsPublisher
            .sink { published.append(contentsOf: $0.0.map(\.transaction.hash)) }
            .store(in: &cancellables)

        XCTAssertTrue(sync(context.syncer).synced, line: line)
        XCTAssertEqual(provider.trc20PageCount, pageCount, line: line)
        XCTAssertEqual(provider.transactionPageCount, pageCount, line: line)
        XCTAssertEqual(published, [FakeHistoryProvider.transactionHash], line: line)
    }

    private func sync(_ syncer: TransactionSyncer) -> SyncState {
        syncer.activate()
        return finalState(publisher: syncer.statePublisher, sync: syncer.sync)
    }

    private func sync(_ syncer: Syncer) -> SyncState {
        syncer.activate()
        return finalState(publisher: syncer.statePublisher, sync: syncer.sync)
    }

    private func finalState(publisher: AnyPublisher<SyncState, Never>, sync: () -> Void) -> SyncState {
        let finished = expectation(description: "finished")
        var result = SyncState.syncing(progress: nil)
        let cancellable = publisher.filter { !$0.syncing }.first().sink {
            result = $0
            finished.fulfill()
        }

        sync()
        wait(for: [finished], timeout: 10)
        cancellable.cancel()

        return result
    }
}

private struct TransactionContext {
    let database: TestDatabase
    let syncerDatabase: TestDatabase
    let syncerStorage: SyncerStorage
    let transactionStorage: TransactionStorage
    let transactionManager: TransactionManager
    let syncer: TransactionSyncer

    init(historyProvider: IHistoryProvider? = nil) throws {
        try self.init(database: TestDatabase(), syncerDatabase: TestDatabase(), historyProvider: historyProvider)
    }

    init(database: TestDatabase, syncerDatabase: TestDatabase, historyProvider: IHistoryProvider? = nil) throws {
        let address = try FakeHistoryProvider.userAddress()
        self.database = database
        self.syncerDatabase = syncerDatabase
        syncerStorage = try SyncerStorage(databaseDirectoryUrl: syncerDatabase.directory, databaseFileName: syncerDatabase.fileName)
        transactionStorage = try TransactionStorage(databaseDirectoryUrl: database.directory, databaseFileName: database.fileName)
        transactionManager = TransactionManager(
            userAddress: address,
            storage: transactionStorage,
            decorationManager: DecorationManager(userAddress: address, storage: transactionStorage)
        )
        syncer = try TransactionSyncer(
            historyProvider: historyProvider ?? FakeHistoryProvider(timestamp: 1_700_000_000_000),
            transactionManager: transactionManager,
            storage: syncerStorage,
            address: address
        )
    }
}

/// One TRC20 transfer to the user and one regular transaction, both at `timestamp`
private struct FakeHistoryProvider: IHistoryProvider {
    static let trc20Hash = Data([0xA1])
    static let transactionHash = Data([0xA2])
    static let balance: BigUInt = 7

    let timestamp: Int
    let transfer: Trc20TransactionResponse

    static func userAddress() throws -> Address {
        try Address(address: "TC54MPJhefAw3De5KLHzox4rNwvTNHfAvP")
    }

    init(timestamp: Int) throws {
        self.timestamp = timestamp
        transfer = try Trc20TransactionResponse(
            transactionId: Self.trc20Hash,
            blockTimestamp: timestamp,
            from: Address(raw: Data(repeating: 1, count: 20)),
            to: Self.userAddress(),
            type: "Transfer",
            value: 1,
            tokenInfo: .init(symbol: "T", address: Address(raw: Data(repeating: 2, count: 20)), decimals: 6, name: "Token")
        )
    }

    func fetchAccountInfo(address _: String) async throws -> AccountInfoResponse {
        AccountInfoResponse(balance: Int(Self.balance), trc20: [:])
    }

    func fetchTransactions(address _: String, minTimestamp: Int, cursor _: String?) async throws -> ([ITransactionResponse], nextCursor: String?) {
        guard minTimestamp <= timestamp else {
            return ([], nil)
        }

        return ([.fake(hash: Self.transactionHash, timestamp: timestamp)], nil)
    }

    func fetchTrc20Transactions(address _: String, minTimestamp: Int, cursor _: String?) async throws -> ([Trc20TransactionResponse], nextCursor: String?) {
        (minTimestamp <= timestamp ? [transfer] : [], nil)
    }
}

/// Pages without a parsed item and always with a next cursor; only the first page of transactions has one
private final class UnparseablePagesProvider: IHistoryProvider {
    private struct UnexpectedCall: Error {}

    private let timestamp: Int
    private let nextCursor: (Int) -> String
    private(set) var trc20PageCount = 0
    private(set) var transactionPageCount = 0

    init(timestamp: Int, nextCursor: @escaping (Int) -> String) {
        self.timestamp = timestamp
        self.nextCursor = nextCursor
    }

    func fetchAccountInfo(address _: String) async throws -> AccountInfoResponse {
        throw UnexpectedCall()
    }

    func fetchTransactions(address _: String, minTimestamp _: Int, cursor: String?) async throws -> ([ITransactionResponse], nextCursor: String?) {
        transactionPageCount += 1
        let transactions: [ITransactionResponse] = cursor == nil ? [.fake(hash: FakeHistoryProvider.transactionHash, timestamp: timestamp)] : []
        return (transactions, nextCursor(transactionPageCount))
    }

    func fetchTrc20Transactions(address _: String, minTimestamp _: Int, cursor _: String?) async throws -> ([Trc20TransactionResponse], nextCursor: String?) {
        trc20PageCount += 1
        return ([], nextCursor(trc20PageCount))
    }
}

private extension ITransactionResponse where Self == TransactionResponse {
    static func fake(hash: Data, timestamp: Int) -> TransactionResponse {
        TransactionResponse(
            txId: hash, blockTimestamp: timestamp, blockNumber: 1, ret: [],
            netUsage: 0, netFee: 0, energyUsage: 0, energyFee: 0, energyUsageTotal: 0, contractsMap: nil
        )
    }
}

extension CreatedTransactionResponse {
    static func fake(hash: Data, timestamp: Int) throws -> CreatedTransactionResponse {
        try CreatedTransactionResponse(JSON: [
            "txID": hash.hs.hex,
            "raw_data_hex": "00",
            "raw_data": [
                "contract": [[String: Any]](), "ref_block_bytes": "", "ref_block_hash": "",
                "expiration": 0, "fee_limit": 0, "timestamp": timestamp,
            ] as [String: Any],
        ])
    }
}

/// Answers every integer RPC (block height, gas estimate) with `intResult`; no account is active
struct FakeNodeProvider: IRpcApiProvider, INodeApiProvider {
    private struct UnexpectedCall: Error {}

    var intResult = 100

    func fetch<T>(rpc _: JsonRpc<T>) async throws -> T {
        guard let result = intResult as? T else {
            throw UnexpectedCall()
        }

        return result
    }

    func fetchAccount(address _: String) async throws -> NodeAccountResponse? {
        nil
    }

    func fetchChainParameters() async throws -> [ChainParameterResponse] {
        throw UnexpectedCall()
    }

    func createTransaction(ownerAddress _: String, toAddress _: String, amount _: Int) async throws -> CreatedTransactionResponse {
        throw UnexpectedCall()
    }

    func triggerSmartContract(
        ownerAddress _: String, contractAddress _: String, functionSelector _: String, parameter _: String,
        callValue _: Int?, callTokenValue _: Int?, tokenId _: Int?, feeLimit _: Int
    ) async throws -> CreatedTransactionResponse {
        throw UnexpectedCall()
    }

    func broadcastTransaction(hexData _: Data) async throws {
        throw UnexpectedCall()
    }

    func broadcastTransaction(createdTransaction _: CreatedTransactionResponse, signature _: Data) async throws {
        throw UnexpectedCall()
    }

    func estimateEnergy(ownerAddress _: String, contractAddress _: String, functionSelector _: String, parameter _: String) async throws -> Int {
        throw UnexpectedCall()
    }
}
