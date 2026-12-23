import HsToolKit

class ChainParameterManager {
    private let nodeApiProvider: INodeApiProvider
    private let storage: SyncerStorage
    private let logger: Logger?

    init(nodeApiProvider: INodeApiProvider, storage: SyncerStorage, logger: Logger? = nil) {
        self.nodeApiProvider = nodeApiProvider
        self.storage = storage
        self.logger = logger
    }

    private func parameter(key: String, defaultValue: Int) -> Int {
        do {
            guard let value = try storage.chainParameter(key: key), value >= 0 else {
                return defaultValue
            }

            return value
        } catch {
            logger?.storageError(error, context: "read chain parameter")
            return defaultValue
        }
    }
}

extension ChainParameterManager {
    var сreateNewAccountFeeInSystemContract: Int {
        parameter(key: "getCreateNewAccountFeeInSystemContract", defaultValue: 1_000_000)
    }

    var сreateAccountFee: Int {
        parameter(key: "getCreateAccountFee", defaultValue: 100_000)
    }

    var transactionFee: Int {
        parameter(key: "getTransactionFee", defaultValue: 1000)
    }

    var energyFee: Int {
        parameter(key: "getEnergyFee", defaultValue: 420)
    }

    var memoFee: Int {
        parameter(key: "getMemoFee", defaultValue: 1_000_000)
    }

    func sync() async throws {
        let parameters = try await nodeApiProvider.fetchChainParameters()
        for parameter in parameters {
            try Task.checkCancellation()
            try storage.saveChainParameter(key: parameter.key, value: parameter.value)
        }
    }
}
