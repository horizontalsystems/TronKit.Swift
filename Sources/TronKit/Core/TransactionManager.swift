import Combine
import Foundation
import HsToolKit

class TransactionManager {
    private let userAddress: Address
    private let storage: TransactionStorage
    private let decorationManager: DecorationManager
    private let logger: Logger?

    private let fullTransactionsSubject = PassthroughSubject<([FullTransaction], Bool), Never>()
    private let fullTransactionsWithTagsSubject = PassthroughSubject<[(transaction: FullTransaction, tags: [TransactionTag])], Never>()

    init(userAddress: Address, storage: TransactionStorage, decorationManager: DecorationManager, logger: Logger? = nil) {
        self.userAddress = userAddress
        self.storage = storage
        self.decorationManager = decorationManager
        self.logger = logger
    }
}

extension TransactionManager {
    var fullTransactionsPublisher: AnyPublisher<([FullTransaction], Bool), Never> {
        fullTransactionsSubject.eraseToAnyPublisher()
    }

    func fullTransactionsPublisher(tagQueries: [TransactionTagQuery]) -> AnyPublisher<[FullTransaction], Never> {
        fullTransactionsWithTagsSubject
            .map { transactionsWithTags in
                transactionsWithTags.compactMap { (transaction: FullTransaction, tags: [TransactionTag]) -> FullTransaction? in
                    for tagQuery in tagQueries {
                        for tag in tags {
                            if tag.conforms(tagQuery: tagQuery) {
                                return transaction
                            }
                        }
                    }

                    return nil
                }
            }
            .filter { transactions in
                transactions.count > 0
            }
            .eraseToAnyPublisher()
    }

    func loadFullTransactions(tagQueries: [TransactionTagQuery], hash: Data?, descending: Bool, limit: Int?) throws -> [FullTransaction] {
        let transactions = try storage.transactionsBefore(tagQueries: tagQueries, hash: hash, descending: descending, limit: limit)
        return try decorationManager.decorate(transactions: transactions)
    }

    func fullTransactions(tagQueries: [TransactionTagQuery], hash: Data?, descending: Bool, limit: Int?) -> [FullTransaction] {
        do {
            return try loadFullTransactions(tagQueries: tagQueries, hash: hash, descending: descending, limit: limit)
        } catch {
            logger?.storageError(error, context: "read transactions")
            return []
        }
    }

    func pendingTransaction() -> [FullTransaction] {
        do {
            return try decorationManager.decorate(transactions: storage.pendingTransactions())
        } catch {
            logger?.storageError(error, context: "read pending transactions")
            return []
        }
    }

    func decorate(contract: Contract) -> TransactionDecoration? {
        decorationManager.decorateTransaction(contract: contract)
    }

    func save(transactionResponses: [ITransactionResponse]) throws {
        let internalTransactionRecords = transactionResponses.compactMap { response -> InternalTransaction? in
            guard let response = response as? InternalTransactionResponse else {
                return nil
            }

            return InternalTransaction(
                transactionHash: response.txId,
                timestamp: response.blockTimestamp,
                from: response.fromAddress,
                to: response.toAddress,
                value: response.data.value,
                internalTxId: response.internalTxId
            )
        }

        let stubRecords = internalTransactionRecords.map { internalTx in
            Transaction(hash: internalTx.transactionHash, timestamp: internalTx.timestamp, isFailed: false, confirmed: true)
        }

        let transactionRecords = transactionResponses.compactMap { response -> Transaction? in
            guard let response = response as? TransactionResponse else {
                return nil
            }

            return Transaction(
                hash: response.txId,
                timestamp: response.blockTimestamp,
                isFailed: response.ret.contains(where: { $0.contractRet != "SUCCESS" }),
                blockNumber: response.blockNumber,
                confirmed: true,
                fee: response.ret.first?.fee,
                netUsage: response.netUsage,
                netFee: response.netFee,
                energyUsage: response.energyUsage,
                energyFee: response.energyFee,
                energyUsageTotal: response.energyUsageTotal,
                contractsMap: response.rawData.contract
            )
        }

        try storage.save(stubs: stubRecords, transactions: transactionRecords, internalTransactions: internalTransactionRecords)
    }

    func save(trc20TransferResponses: [Trc20TransactionResponse]) throws {
        let trc20TransferRecords = trc20TransferResponses.compactMap { response -> Trc20EventRecord? in
            Trc20EventRecord(
                transactionHash: response.transactionId,
                type: response.type,
                blockTimestamp: response.blockTimestamp,
                contractAddress: response.tokenInfo.address,
                from: response.from,
                to: response.to,
                value: response.value,
                tokenName: response.tokenInfo.name,
                tokenSymbol: response.tokenInfo.symbol,
                tokenDecimal: response.tokenInfo.decimals
            )
        }

        let stubRecords = trc20TransferRecords.map { transfer in
            Transaction(hash: transfer.transactionHash, timestamp: transfer.blockTimestamp, isFailed: false, confirmed: true)
        }

        try storage.save(stubs: stubRecords, trc20Transfers: trc20TransferRecords)
    }

    func process(initial: Bool) throws {
        try process(transactions: storage.unprocessedTransactions(), initial: initial)
    }

    /// Only this transaction: other unprocessed rows may belong to a restored history that is still being synced
    private func process(hash: Data) throws {
        guard let transaction = try storage.transaction(hash: hash), !transaction.processed else {
            return
        }

        try process(transactions: [transaction], initial: false)
    }

    private func process(transactions: [Transaction], initial: Bool) throws {
        guard !transactions.isEmpty else {
            return
        }

        let fullTransactionsWithTags = try decorationManager.decorate(transactions: transactions).map {
            (transaction: $0, tags: $0.decoration.tags(userAddress: userAddress))
        }

        let processedHashes = try storage.saveProcessed(fullTransactionsWithTags.map { fullTransaction, tags in
            let hash = fullTransaction.transaction.hash
            return (transaction: fullTransaction.transaction, tags: tags.map { TransactionTagRecord(transactionHash: hash, tag: $0) })
        })

        let processed = fullTransactionsWithTags.filter { processedHashes.contains($0.transaction.transaction.hash) }

        guard !processed.isEmpty else {
            return
        }

        fullTransactionsSubject.send((processed.map(\.transaction), initial))
        fullTransactionsWithTagsSubject.send(processed)
    }

    /// Never throws: the transaction is already broadcast, and an error would invite a second send
    func handle(newTransaction response: CreatedTransactionResponse) {
        let transaction = Transaction(
            hash: response.txID,
            timestamp: response.rawData.timestamp,
            isFailed: false,
            blockNumber: nil,
            confirmed: false,
            contractsMap: response.rawData.contract
        )

        do {
            if try storage.saveUnlessConfirmed(transaction: transaction) {
                try process(hash: transaction.hash)
            }
        } catch {
            logger?.storageError(error, context: "save sent transaction")
        }
    }

    func handle(pendingHash hash: Data, timestamp: Int, contractsMap: Any) {
        let transaction = Transaction(
            hash: hash,
            timestamp: timestamp,
            isFailed: false,
            blockNumber: nil,
            confirmed: false,
            contractsMap: contractsMap
        )

        do {
            if try storage.saveIfAbsent(transaction: transaction) {
                try process(hash: hash)
            }
        } catch {
            logger?.storageError(error, context: "save pending transaction")
        }
    }

    /// Flip a still-pending injected row to failed (e.g. an externally broadcast transfer that never made it on-chain
    /// by its deadline). No-op if the row is missing, already confirmed (never override a real confirm), or already failed.
    /// Rebuilds the row processed=false so process() re-emits the failed state.
    func markFailed(hash: Data) {
        do {
            if try storage.markFailed(hash: hash) {
                try process(hash: hash)
            }
        } catch {
            logger?.storageError(error, context: "mark pending transaction failed")
        }
    }

    func tagTokens() -> [TagToken] {
        do {
            return try storage.tagTokens()
        } catch {
            logger?.storageError(error, context: "read tag tokens")
            return []
        }
    }
}

public protocol ITransactionDecorator {
    func decoration(contract: TriggerSmartContract, internalTransactions: [InternalTransaction], events: [Event]) -> TransactionDecoration?
}
