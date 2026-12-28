import BigInt
import Combine
import Foundation
import HdWalletKit
import HsCryptoKit
import HsToolKit

public class Kit {
    private let syncer: Syncer
    private let transactionSyncer: TransactionSyncer?
    private let accountInfoManager: AccountInfoManager
    private let allowanceManager: AllowanceManager
    private let transactionManager: TransactionManager
    private let transactionSender: TransactionSender
    private let feeProvider: FeeProvider

    public let address: Address
    public let network: Network
    public let uniqueId: String
    public let logger: Logger

    init(
        address: Address, network: Network, uniqueId: String,
        syncer: Syncer,
        transactionSyncer: TransactionSyncer?,
        accountInfoManager: AccountInfoManager,
        allowanceManager: AllowanceManager,
        transactionManager: TransactionManager,
        transactionSender: TransactionSender,
        feeProvider: FeeProvider,
        logger: Logger
    ) {
        self.address = address
        self.network = network
        self.uniqueId = uniqueId
        self.syncer = syncer
        self.transactionSyncer = transactionSyncer
        self.accountInfoManager = accountInfoManager
        self.allowanceManager = allowanceManager
        self.transactionManager = transactionManager
        self.transactionSender = transactionSender
        self.feeProvider = feeProvider
        self.logger = logger
    }

    deinit {
        // A running sync keeps its syncer and the storages alive until it ends. No state is published from here.
        syncer.cancel()
        transactionSyncer?.cancel()
    }
}

// MARK: - Public API

public extension Kit {
    var lastBlockHeight: Int? {
        syncer.lastBlockHeight
    }

    var syncState: SyncState {
        syncer.state
    }

    var transactionsSyncState: SyncState {
        transactionSyncer?.state ?? .notSynced(error: SyncError.noTransactionSource)
    }

    var accountActive: Bool {
        accountInfoManager.accountActive
    }

    var trxBalance: BigUInt {
        accountInfoManager.trxBalance
    }

    var receiveAddress: Address {
        address
    }

    var lastBlockHeightPublisher: AnyPublisher<Int, Never> {
        syncer.lastBlockHeightPublisher
    }

    var syncStatePublisher: AnyPublisher<SyncState, Never> {
        syncer.statePublisher
    }

    var transactionsSyncStatePublisher: AnyPublisher<SyncState, Never> {
        if let transactionSyncer {
            return transactionSyncer.statePublisher
        }
        return Just(.notSynced(error: SyncError.noTransactionSource)).eraseToAnyPublisher()
    }

    var trxBalancePublisher: AnyPublisher<BigUInt, Never> {
        accountInfoManager.trxBalancePublisher
    }

    var accountActivePublisher: AnyPublisher<Bool, Never> {
        accountInfoManager.accountActivePublisher
    }

    var allTransactionsPublisher: AnyPublisher<([FullTransaction], Bool), Never> {
        transactionManager.fullTransactionsPublisher
    }

    func trc20Balance(contractAddress: Address) -> BigUInt {
        accountInfoManager.trc20Balance(contractAddress: contractAddress)
    }

    func trc20BalancePublisher(contractAddress: Address) -> AnyPublisher<BigUInt, Never> {
        accountInfoManager.trc20BalancePublisher(contractAddress: contractAddress)
    }

    func transactionsPublisher(tagQueries: [TransactionTagQuery]) -> AnyPublisher<[FullTransaction], Never> {
        transactionManager.fullTransactionsPublisher(tagQueries: tagQueries)
    }

    func transactions(tagQueries: [TransactionTagQuery], hash: Data? = nil, descending: Bool, limit: Int? = nil) -> [FullTransaction] {
        transactionManager.fullTransactions(tagQueries: tagQueries, hash: hash, descending: descending, limit: limit)
    }

    /// Same as `transactions(...)`, but a storage error is thrown instead of returning an empty list
    func loadTransactions(tagQueries: [TransactionTagQuery], hash: Data? = nil, descending: Bool, limit: Int? = nil) throws -> [FullTransaction] {
        try DatabaseFailure.wrapping {
            try transactionManager.loadFullTransactions(tagQueries: tagQueries, hash: hash, descending: descending, limit: limit)
        }
    }

    func pendingTransactions() -> [FullTransaction] {
        transactionManager.pendingTransaction()
    }

    /// With a `memo` the bandwidth covers its bytes and the fees include `.memo`, which is not part of `fee_limit`.
    /// A non-nil empty `memo` throws.
    func estimateFee(contract: Contract, memo: Data? = nil) async throws -> [Fee] {
        try await feeProvider.estimateFee(contract: contract, memo: memo)
    }

    func estimateFee(createdTransaction: CreatedTransactionResponse) async throws -> [Fee] {
        guard let contract = try? ContractHelper.contractsFrom(jsonMap: createdTransaction.rawData.contract).first else {
            throw SendError.notSupportedContract
        }

        // Read from the bytes that will be signed
        let data = try Protocol_Transaction.raw(serializedBytes: createdTransaction.rawDataHex).data
        return try await estimateFee(contract: contract, memo: data.isEmpty ? nil : data)
    }

    func decorate(contract: Contract) -> TransactionDecoration? {
        transactionManager.decorate(contract: contract)
    }

    func allowance(contractAddress: Address, spenderAddress: Address) async throws -> String {
        try await allowanceManager.allowance(contractAddress: contractAddress, spenderAddress: spenderAddress).description
    }

    func transferContract(toAddress: Address, value: Int) -> TransferContract {
        TransferContract(amount: value, ownerAddress: address, toAddress: toAddress)
    }

    func transferTrc20TriggerSmartContract(contractAddress: Address, toAddress: Address, amount: BigUInt) -> TriggerSmartContract {
        let transferMethod = TransferMethod(to: toAddress, value: amount)
        let data = transferMethod.encodedABI().hs.hex
        let parameter = ContractMethodHelper.encodedABI(methodId: Data(), arguments: transferMethod.arguments).hs.hex

        return TriggerSmartContract(
            data: data, ownerAddress: address, contractAddress: contractAddress,
            callValue: nil, callTokenValue: nil, tokenId: nil,
            functionSelector: TransferMethod.methodSignature, parameter: parameter
        )
    }

    /// Optimistically show an outgoing TRC20 transfer as pending in history, keyed by its on-chain `hash`, before the
    /// natural sync sees it (e.g. a transfer broadcast externally on behalf of this watched address). Decorates as outgoing via
    /// the fabricated TriggerSmartContract (owner = this address); confirms itself when the on-chain tx is synced under
    /// the same hash. Inject-once (guarded in TransactionManager) — never downgrades an existing row.
    func handlePendingTrc20Transfer(hash: Data, contractAddress: Address, toAddress: Address, amount: BigUInt, timestamp: Int) {
        let trigger = transferTrc20TriggerSmartContract(contractAddress: contractAddress, toAddress: toAddress, amount: amount)
        let value: [String: Any] = [
            "data": trigger.data,
            "owner_address": address.hex,
            "contract_address": contractAddress.hex,
            "call_value": 0, // required by TriggerSmartContract.init(map:) — its absence falls back to UnknownContract
        ]
        let contractsMap: [[String: Any]] = [["type": TriggerSmartContract.type, "parameter": ["value": value]]]
        transactionManager.handle(pendingHash: hash, timestamp: timestamp, contractsMap: contractsMap)
    }

    /// Flip a previously-injected pending row (see `handlePendingTrc20Transfer`) to failed. No-op if already confirmed.
    func markPendingTransferFailed(hash: Data) {
        transactionManager.markFailed(hash: hash)
    }

    func approveTrc20TriggerSmartContract(contractAddress: Address, spender: Address, amount: BigUInt) -> TriggerSmartContract {
        let approveMethod = ApproveMethod(spender: spender, value: amount)
        let data = approveMethod.encodedABI().hs.hex
        let parameter = ContractMethodHelper.encodedABI(methodId: Data(), arguments: approveMethod.arguments).hs.hex

        return TriggerSmartContract(
            data: data, ownerAddress: address, contractAddress: contractAddress,
            callValue: nil, callTokenValue: nil, tokenId: nil,
            functionSelector: ApproveMethod.methodSignature, parameter: parameter
        )
    }

    func watchTrc20(contractAddress: Address) {
        accountInfoManager.watchTrc20(contractAddress: contractAddress)
    }

    func tagTokens() -> [TagToken] {
        transactionManager.tagTokens()
    }

    /// When `memo` is given, no transaction is broadcast unless its `raw_data.data` is exactly these bytes.
    /// The returned `txID` is the hash of the broadcast transaction. An empty `memo` throws `SendError.invalidParameter`.
    ///
    /// An error thrown during the broadcast (timeout, cancellation, lost reply) does not prove that the transaction was not sent:
    /// do not resend without checking.
    ///
    /// Only the hash of the transaction goes to `signer`. Nothing is broadcast when it throws (its error is thrown as it is)
    /// or returns anything but a signature of that hash by its public key (`SignError`).
    @discardableResult func send(contract: Contract, signer: any ISigner, feeLimit: Int? = 0, memo: Data? = nil) async throws -> CreatedTransactionResponse {
        let newTransaction = try await transactionSender.sendTransaction(contract: contract, signer: signer, feeLimit: feeLimit, memo: memo)
        transactionManager.handle(newTransaction: newTransaction)
        return newTransaction
    }

    func send(createdTransaction: CreatedTransactionResponse, signer: any ISigner) async throws {
        try await transactionSender.broadcastTransaction(createdTransaction: createdTransaction, signer: signer)
        transactionManager.handle(newTransaction: createdTransaction)
    }

    func accountActive(address: Address) async throws -> Bool {
        try await feeProvider.isAccountActive(address: address)
    }

    func start() {
        // Before the first published state, whose subscriber may call `stop`; the plain `sync` below respects it
        transactionSyncer?.activate()
        syncer.start()
        transactionSyncer?.sync()
    }

    func stop() {
        syncer.stop()
        transactionSyncer?.stop()
    }

    func refresh() {
        transactionSyncer?.activate()
        syncer.refresh()
        transactionSyncer?.sync()
    }

    func fetchTransaction(hash _: Data) async throws -> FullTransaction {
        throw SyncError.notStarted
    }
}

// MARK: - Factory

public extension Kit {
    static func clear(exceptFor excludedFiles: [String]) throws {
        let fileManager = FileManager.default
        let fileUrls = try fileManager.contentsOfDirectory(at: dataDirectoryUrl(), includingPropertiesForKeys: nil)

        for filename in fileUrls {
            if !excludedFiles.contains(where: { filename.lastPathComponent.contains($0) }) {
                try fileManager.removeItem(at: filename)
            }
        }
    }

    static func instance(
        address: Address,
        network: Network,
        walletId: String,
        rpcSource: RpcSource,
        transactionSource: TransactionSource?,
        minLogLevel: Logger.Level = .error,
        gaslessAccount: Bool = false
    ) throws -> Kit {
        let logger = Logger(minLogLevel: minLogLevel)
        let uniqueId = "\(walletId)-\(network.rawValue)"
        let networkManager = NetworkManager(logger: logger)

        // RPC + Node provider over the nodes of the RpcSource, failing over between them per request
        let tronProvider = TronNodeProvider(networkManager: networkManager, nodes: rpcSource.nodes)

        // Build history provider from TransactionSource
        let historyProvider: IHistoryProvider? = transactionSource.map { source in
            switch source.type {
            case let .tronGrid(url, apiKeys):
                return TronGridProvider(networkManager: networkManager, baseUrl: url.absoluteString, apiKeys: apiKeys)
            case let .tronScan(url, apiKey):
                return TronScanProvider(networkManager: networkManager, baseUrl: url.absoluteString, apiKey: apiKey)
            }
        }

        let reachabilityManager = ReachabilityManager()
        let databaseDirectoryUrl = try dataDirectoryUrl()
        let syncerStorage = try DatabaseFailure.wrapping {
            try SyncerStorage(databaseDirectoryUrl: databaseDirectoryUrl, databaseFileName: "syncer-state-storage-\(uniqueId)")
        }
        let accountInfoStorage = try DatabaseFailure.wrapping {
            try AccountInfoStorage(databaseDirectoryUrl: databaseDirectoryUrl, databaseFileName: "account-info-storage-\(uniqueId)")
        }
        let transactionStorage = try DatabaseFailure.wrapping {
            try TransactionStorage(databaseDirectoryUrl: databaseDirectoryUrl, databaseFileName: "transactions-storage-\(uniqueId)")
        }

        let accountInfoManager = AccountInfoManager(storage: accountInfoStorage, logger: logger)
        let decorationManager = DecorationManager(userAddress: address, storage: transactionStorage)
        let transactionManager = TransactionManager(userAddress: address, storage: transactionStorage, decorationManager: decorationManager, logger: logger)

        let chainParameterManager = ChainParameterManager(nodeApiProvider: tronProvider, storage: syncerStorage, logger: logger)
        let feeProvider = FeeProvider(rpcApiProvider: tronProvider, nodeApiProvider: tronProvider, chainParameterManager: chainParameterManager)

        let syncTimer = SyncTimer(reachabilityManager: reachabilityManager, syncInterval: 30)
        let syncer = Syncer(
            accountInfoManager: accountInfoManager,
            chainParameterManager: chainParameterManager,
            syncTimer: syncTimer,
            rpcApiProvider: tronProvider,
            nodeApiProvider: tronProvider,
            historyProvider: historyProvider,
            storage: syncerStorage,
            address: address,
            gaslessAccount: gaslessAccount,
            logger: logger
        )

        let transactionSyncer = historyProvider.map {
            TransactionSyncer(historyProvider: $0, transactionManager: transactionManager, storage: syncerStorage, address: address)
        }
        syncer.transactionSyncer = transactionSyncer

        let transactionSender = TransactionSender(nodeApiProvider: tronProvider)
        let allowanceManager = AllowanceManager(rpcApiProvider: tronProvider, address: address)

        let kit = Kit(
            address: address, network: network, uniqueId: uniqueId,
            syncer: syncer,
            transactionSyncer: transactionSyncer,
            accountInfoManager: accountInfoManager,
            allowanceManager: allowanceManager,
            transactionManager: transactionManager,
            transactionSender: transactionSender,
            feeProvider: feeProvider,
            logger: logger
        )

        decorationManager.add(transactionDecorator: Trc20TransactionDecorator(address: address))

        return kit
    }

    static func call(networkManager: NetworkManager, network: Network, contractAddress: Address, data: Data, apiKeys: [String]) async throws -> Data {
        let provider = TronNodeProvider(networkManager: networkManager, nodes: [.tronGrid(network: network, apiKeys: apiKeys)])
        return try await provider.fetch(rpc: CallJsonRpc(contractAddress: contractAddress, data: data))
    }

    private static func dataDirectoryUrl() throws -> URL {
        let fileManager = FileManager.default
        let url = try fileManager
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("tron-kit", isDirectory: true)
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

// MARK: - Error Types

public extension Kit {
    enum SyncError: Error {
        case notStarted
        case noNetworkConnection
        case noTransactionSource
    }

    enum SendError: Error {
        case notSupportedContract
        case abnormalSend
        case invalidParameter
    }

    /// Why a transaction created by the node was refused. It was not broadcast. All cases but `unexpectedData` apply only to a send with a memo
    enum SendVerificationError: Error, Equatable {
        /// The node's transaction carries `data` that was not requested
        case unexpectedData
        /// The bytes to sign do not carry exactly the requested memo
        case memoMismatch
        /// The contract type or type URL is not the requested contract's
        case contractTypeMismatch
        /// `fee_limit` is not the requested one (0 for a TRX transfer)
        case feeLimitMismatch
        /// `ref_block_num`, `auths`, `scripts`, the contract's `provider`, `ContractName` or `Permission_id`, or an unknown field is present
        case unexpectedField
        /// The reference block bytes/hash or the expiration are missing or mis-sized
        case malformedReference
        /// The expiration is more than 1 hour after the device's current time
        case expirationTooFar
        /// The transaction is not byte for byte the one the kit builds for the request
        case notReproducible
    }

    /// Why the result of an `ISigner` was refused. Nothing was broadcast
    enum SignError: Error, Equatable {
        /// The signer's public key is not a point on secp256k1 in compressed or uncompressed form
        case invalidPublicKey
        /// The signature is not 65 bytes
        case invalidSignatureLength
        /// The signature has an unknown recovery id, or is not a signature of the hash by the signer's public key
        case invalidSignature
    }
}
