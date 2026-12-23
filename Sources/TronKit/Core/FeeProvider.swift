import BigInt
import Foundation
import SwiftProtobuf

class FeeProvider {
    private let rpcApiProvider: IRpcApiProvider
    private let nodeApiProvider: INodeApiProvider
    private let chainParameterManager: ChainParameterManager

    init(rpcApiProvider: IRpcApiProvider, nodeApiProvider: INodeApiProvider, chainParameterManager: ChainParameterManager) {
        self.rpcApiProvider = rpcApiProvider
        self.nodeApiProvider = nodeApiProvider
        self.chainParameterManager = chainParameterManager
    }

    private func feesForAccountActivation(memo: Data?) throws -> [Fee] {
        let transactionFee = chainParameterManager.transactionFee

        var fees: [Fee] = [
            .bandwidth(points: transactionFee > 0 ? chainParameterManager.сreateAccountFee / transactionFee : 0, price: transactionFee),
            .accountActivation(amount: chainParameterManager.сreateNewAccountFeeInSystemContract),
        ]

        if memo != nil {
            fees.append(.memo(amount: chainParameterManager.memoFee))
        }

        return try Self.validated(fees: fees)
    }

    /// Throws when the total of the fees does not fit `Int`, so that callers can sum them
    private static func validated(fees: [Fee]) throws -> [Fee] {
        var total = 0

        for fee in fees {
            let amount: Int

            switch fee {
            case let .bandwidth(points, price): amount = try product(points, price)
            case let .energy(required, price): amount = try product(required, price)
            case let .accountActivation(value): amount = value
            case let .memo(value): amount = value
            }

            let (sum, overflow) = total.addingReportingOverflow(amount)

            guard !overflow else {
                throw FeeError.invalidValue
            }

            total = sum
        }

        return fees
    }

    private static func product(_ lhs: Int, _ rhs: Int) throws -> Int {
        let (value, overflow) = lhs.multipliedReportingOverflow(by: rhs)

        guard !overflow else {
            throw FeeError.invalidValue
        }

        return value
    }

    func isAccountActive(address: Address) async throws -> Bool {
        try await nodeApiProvider.fetchAccount(address: address.base58) != nil
    }
}

extension FeeProvider {
    func estimateFee(contract: Contract, memo: Data? = nil) async throws -> [Fee] {
        if let memo, memo.isEmpty {
            throw FeeError.invalidValue
        }

        var fees = [Fee]()
        var feeLimit: Int64 = 0

        switch contract {
        case let contract as TransferContract:
            if try await !isAccountActive(address: contract.toAddress) {
                return try feesForAccountActivation(memo: memo)
            }

        case let contract as TransferAssetContract:
            if try await !isAccountActive(address: contract.toAddress) {
                return try feesForAccountActivation(memo: memo)
            }

        case let contract as TriggerSmartContract:
            let callValue = contract.callValue

            guard callValue.map({ $0 >= 0 }) ?? true, let data = contract.data.hs.hexData else {
                throw FeeError.invalidValue
            }

            let energyPrice = chainParameterManager.energyFee
            let energyRequired = try await rpcApiProvider.fetch(
                rpc: EstimateGasJsonRpc(
                    from: contract.ownerAddress,
                    to: contract.contractAddress,
                    amount: callValue.map { BigUInt($0) },
                    gasPrice: 1,
                    data: data
                )
            )

            feeLimit = try Int64(Self.product(energyRequired, energyPrice))
            fees.append(.energy(required: energyRequired, price: energyPrice))

        default: throw FeeProvider.FeeError.notSupportedContract
        }

        guard let supportedContract = contract as? SupportedContract else {
            throw FeeProvider.FeeError.notSupportedContract
        }

        var contractMessage = Protocol_Transaction.Contract()
        contractMessage.parameter = try Google_Protobuf_Any(message: supportedContract.protoMessage)
        contractMessage.type = supportedContract.protoContractType

        let currentTime = Int64(Date().timeIntervalSince1970 * 1000)
        var rawData = Protocol_Transaction.raw()
        rawData.contract = [contractMessage]
        rawData.refBlockBytes = Data(repeating: 0, count: 2)
        rawData.refBlockHash = Data(repeating: 0, count: 8)
        rawData.expiration = currentTime
        rawData.timestamp = currentTime
        rawData.feeLimit = feeLimit

        if let memo {
            rawData.data = memo
        }

        var transaction = Protocol_Transaction()
        transaction.rawData = rawData
        transaction.signature = [Data(repeating: 0, count: 65)]

        let bandwidthPoints = try transaction.serializedData().count + 64
        let bandwidthPointPrice = chainParameterManager.transactionFee
        fees.append(.bandwidth(points: bandwidthPoints, price: bandwidthPointPrice))

        if memo != nil {
            fees.append(.memo(amount: chainParameterManager.memoFee))
        }

        return try Self.validated(fees: fees)
    }
}

extension FeeProvider {
    enum FeeError: Error {
        case notSupportedContract
        case invalidValue
    }
}

public enum Fee {
    case bandwidth(points: Int, price: Int)
    case energy(required: Int, price: Int)
    case accountActivation(amount: Int)

    /// Sun charged by the network when the transaction carries `raw_data.data`. Not a resource cost, so not part of `fee_limit`
    case memo(amount: Int)
}
