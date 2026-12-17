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

        var transactionRecords = internalTransactionRecords.map { internalTx in
            Transaction(hash: internalTx.transactionHash, timestamp: internalTx.timestamp, isFailed: false, confirmed: true)
        }
        try storage.save(transactions: transactionRecords, replaceOnConflict: false)
        try storage.save(internalTransactions: internalTransactionRecords)

        transactionRecords = transactionResponses.compactMap { response in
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
        try storage.save(transactions: transactionRecords, replaceOnConflict: true)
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

        let transactionRecords = trc20TransferRecords.map { transfer in
            Transaction(hash: transfer.transactionHash, timestamp: transfer.blockTimestamp, isFailed: false, confirmed: true)
        }

        try storage.save(transactions: transactionRecords, replaceOnConflict: false)
        try storage.save(trc20Transfers: trc20TransferRecords)
    }

    func process(initial: Bool) throws {
        let transactions = try storage.unprocessedTransactions()

        guard !transactions.isEmpty else {
            return
        }

        let fullTransactions = try decorationManager.decorate(transactions: transactions)

        var fullTransactionsWithTags = [(transaction: FullTransaction, tags: [TransactionTag])]()
        var tagRecords = [TransactionTagRecord]()

        for fullTransaction in fullTransactions {
            let tags = fullTransaction.decoration.tags(userAddress: userAddress)
            tagRecords.append(contentsOf: tags.map {
                TransactionTagRecord(transactionHash: fullTransaction.transaction.hash, tag: $0)
            })
            fullTransactionsWithTags.append((transaction: fullTransaction, tags: tags))
        }

        try storage.saveProcessed(hashes: transactions.map(\.hash), tags: tagRecords)

        fullTransactionsSubject.send((fullTransactions, initial))
        fullTransactionsWithTagsSubject.send(fullTransactionsWithTags)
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
            try storage.save(transactions: [transaction], replaceOnConflict: true)
            try process(initial: false)
        } catch {
            logger?.storageError(error, context: "save sent transaction")
        }
    }

    func handle(pendingHash hash: Data, timestamp: Int, contractsMap: Any) {
        do {
            guard try storage.transaction(hash: hash) == nil else {
                return
            }

            let transaction = Transaction(
                hash: hash,
                timestamp: timestamp,
                isFailed: false,
                blockNumber: nil,
                confirmed: false,
                contractsMap: contractsMap
            )

            try storage.save(transactions: [transaction], replaceOnConflict: true)
            try process(initial: false)
        } catch {
            logger?.storageError(error, context: "save pending transaction")
        }
    }

    /// Flip a still-pending injected row to failed (e.g. an externally broadcast transfer that never made it on-chain
    /// by its deadline). No-op if the row is missing, already confirmed (never override a real confirm), or already failed.
    /// Rebuilds the row processed=false so process() re-emits the failed state.
    func markFailed(hash: Data) {
        do {
            guard let existing = try storage.transaction(hash: hash), !existing.confirmed, !existing.isFailed else {
                return
            }

            let failed = Transaction(
                hash: existing.hash,
                timestamp: existing.timestamp,
                isFailed: true,
                blockNumber: existing.blockNumber,
                confirmed: false,
                fee: existing.fee,
                netUsage: existing.netUsage,
                netFee: existing.netFee,
                energyUsage: existing.energyUsage,
                energyFee: existing.energyFee,
                energyUsageTotal: existing.energyUsageTotal,
                contractsRaw: existing.contractsRaw
            )

            try storage.save(transactions: [failed], replaceOnConflict: true)
            try process(initial: false)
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
