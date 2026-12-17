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

    init() throws {
        try self.init(database: TestDatabase(), syncerDatabase: TestDatabase())
    }

    init(database: TestDatabase, syncerDatabase: TestDatabase) throws {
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
            historyProvider: FakeHistoryProvider(timestamp: 1_700_000_000_000),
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

        let transaction = TransactionResponse(
            txId: Self.transactionHash, blockTimestamp: timestamp, blockNumber: 1, ret: [],
            netUsage: 0, netFee: 0, energyUsage: 0, energyFee: 0, energyUsageTotal: 0, contractsMap: nil
        )

        return ([transaction], nil)
    }

    func fetchTrc20Transactions(address _: String, minTimestamp: Int, cursor _: String?) async throws -> ([Trc20TransactionResponse], nextCursor: String?) {
        (minTimestamp <= timestamp ? [transfer] : [], nil)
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
