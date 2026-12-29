import Foundation
import HsCryptoKit
import SwiftProtobuf

class TransactionSender {
    /// Nodes set the expiration a minute ahead by default. In milliseconds
    private static let maxExpirationInterval: Int64 = 60 * 60 * 1000

    private let nodeApiProvider: INodeApiProvider

    init(nodeApiProvider: INodeApiProvider) {
        self.nodeApiProvider = nodeApiProvider
    }
}

extension TransactionSender {
    func sendTransaction(contract: Contract, signer: any ISigner, feeLimit: Int?, memo: Data?) async throws -> CreatedTransactionResponse {
        if let memo, memo.isEmpty {
            throw Kit.SendError.invalidParameter
        }

        var createdTransaction: CreatedTransactionResponse

        guard let contract = contract as? SupportedContract else {
            throw Kit.SendError.notSupportedContract
        }

        switch contract {
        case let transfer as TransferContract:
            createdTransaction = try await nodeApiProvider.createTransaction(
                ownerAddress: transfer.ownerAddress.hex,
                toAddress: transfer.toAddress.hex,
                amount: transfer.amount
            )

        case let smartContract as TriggerSmartContract:
            guard let functionSelector = smartContract.functionSelector,
                  let parameter = smartContract.parameter,
                  let feeLimit
            else {
                throw Kit.SendError.invalidParameter
            }

            createdTransaction = try await nodeApiProvider.triggerSmartContract(
                ownerAddress: smartContract.ownerAddress.hex,
                contractAddress: smartContract.contractAddress.hex,
                functionSelector: functionSelector,
                parameter: parameter,
                callValue: smartContract.callValue,
                callTokenValue: smartContract.callTokenValue,
                tokenId: smartContract.tokenId,
                feeLimit: feeLimit
            )

        default: throw Kit.SendError.notSupportedContract
        }

        let rawData = try Protocol_Transaction.raw(serializedBytes: createdTransaction.rawDataHex)

        guard rawData.contract.count == 1,
              let contractMessage = rawData.contract.first,
              try contractMessage.parameter.value == (contract.protoMessage.serializedData())
        else {
            throw Kit.SendError.abnormalSend
        }

        let hash = try Self.verifiedHash(rawDataHex: createdTransaction.rawDataHex, txID: createdTransaction.txID)

        guard rawData.data.isEmpty else {
            throw Kit.SendVerificationError.unexpectedData
        }

        if let memo {
            try Self.verifyNodeTransaction(raw: rawData, bytes: createdTransaction.rawDataHex, contract: contract, feeLimit: feeLimit, now: Date())
            return try await send(memo: memo, createdTransaction: createdTransaction, nodeRaw: rawData, signer: signer)
        }

        let signature = try await Self.signature(hash: hash, signer: signer)

        var transaction = Protocol_Transaction()
        transaction.rawData = rawData
        transaction.signature = [signature]

        try await nodeApiProvider.broadcastTransaction(hexData: transaction.serializedData())

        return createdTransaction
    }

    /// Expects `nodeRaw` to be verified. The hash to sign is computed here, since the node's one does not cover the memo.
    private func send(memo: Data, createdTransaction: CreatedTransactionResponse, nodeRaw: Protocol_Transaction.raw, signer: any ISigner) async throws -> CreatedTransactionResponse {
        var memoRaw = nodeRaw
        memoRaw.data = memo

        let bytes = try memoRaw.serializedData()
        let signable = try Self.verifiedMemoRawData(bytes: bytes, nodeRaw: nodeRaw, memo: memo)

        let hash = Crypto.sha256(bytes)
        let signature = try await Self.signature(hash: hash, signer: signer)

        var transaction = Protocol_Transaction()
        transaction.rawData = signable
        transaction.signature = [signature]

        let hexData = try transaction.serializedData()

        guard Self.carries(rawData: bytes, in: hexData) else {
            throw Kit.SendVerificationError.notReproducible
        }

        // Nothing may throw after the broadcast: an error would look like a failed send and invite a second one
        let result = createdTransaction.withMemo(memo, txID: hash, rawDataHex: bytes)

        try await nodeApiProvider.broadcastTransaction(hexData: hexData)

        return result
    }

    func broadcastTransaction(createdTransaction: CreatedTransactionResponse, signer: any ISigner) async throws {
        let hash = try Self.verifiedHash(rawDataHex: createdTransaction.rawDataHex, txID: createdTransaction.txID)
        let signature = try await Self.signature(hash: hash, signer: signer)
        return try await nodeApiProvider.broadcastTransaction(createdTransaction: createdTransaction, signature: signature)
    }

    /// The signer is not trusted to return what was asked for: a signature of another key or another hash is an error.
    /// A signer's own error, a cancellation included, is thrown as it is.
    static func signature(hash: Data, signer: any ISigner) async throws -> Data {
        let publicKey = try PublicKey(data: signer.publicKey).compressed
        let signature = try await Data(signer.sign(digest: hash))

        // The signer may have returned after a cancellation without noticing it
        try Task.checkCancellation()

        guard signature.count == 65 else {
            throw Kit.SignError.invalidSignatureLength
        }

        // secp256k1 aborts on a recovery id above 3
        guard signature[64] <= 1, Crypto.ellipticPublicKey(signature: signature, of: hash, compressed: true) == publicKey else {
            throw Kit.SignError.invalidSignature
        }

        return signature
    }

    /// The hash to sign: SHA-256 of the raw-data bytes, which must equal the given `txID`. The given `txID` itself is never signed.
    static func verifiedHash(rawDataHex: Data, txID: Data) throws -> Data {
        let hash = Crypto.sha256(rawDataHex)

        guard hash == txID else {
            throw Kit.SendError.abnormalSend
        }

        return hash
    }

    /// Runs only for memo sends. The specific checks name the reason; the final comparison refuses any other difference from the requested transaction.
    static func verifyNodeTransaction(raw: Protocol_Transaction.raw, bytes: Data, contract: SupportedContract, feeLimit: Int?, now: Date) throws {
        let expectedParameter = try Google_Protobuf_Any(message: contract.protoMessage)

        guard let contractMessage = raw.contract.first,
              contractMessage.type == contract.protoContractType,
              contractMessage.parameter.typeURL == expectedParameter.typeURL
        else {
            throw Kit.SendVerificationError.contractTypeMismatch
        }

        // The node takes no fee limit for a TRX transfer
        let expectedFeeLimit = contract is TransferContract ? 0 : feeLimit.map { Int64($0) }

        guard let expectedFeeLimit, raw.feeLimit == expectedFeeLimit else {
            throw Kit.SendVerificationError.feeLimitMismatch
        }

        guard raw.refBlockNum == 0, raw.auths.isEmpty, raw.scripts.isEmpty, raw.unknownFields.data.isEmpty,
              contractMessage.provider.isEmpty, contractMessage.contractName.isEmpty, contractMessage.permissionID == 0,
              contractMessage.unknownFields.data.isEmpty, contractMessage.parameter.unknownFields.data.isEmpty
        else {
            throw Kit.SendVerificationError.unexpectedField
        }

        guard raw.refBlockBytes.count == 2, raw.refBlockHash.count == 8, raw.expiration > 0 else {
            throw Kit.SendVerificationError.malformedReference
        }

        // Only an upper bound: the network itself refuses an expired transaction, and a device clock running ahead must not block sends
        guard raw.expiration <= Int64(now.timeIntervalSince1970 * 1000) + maxExpirationInterval else {
            throw Kit.SendVerificationError.expirationTooFar
        }

        var expectedMessage = Protocol_Transaction.Contract()
        expectedMessage.type = contract.protoContractType
        expectedMessage.parameter = expectedParameter

        var expected = Protocol_Transaction.raw()
        expected.refBlockBytes = raw.refBlockBytes
        expected.refBlockHash = raw.refBlockHash
        expected.expiration = raw.expiration
        expected.timestamp = raw.timestamp
        expected.feeLimit = expectedFeeLimit
        expected.contract = [expectedMessage]

        // Bytes, not messages: SwiftProtobuf holds a packed `Any` and a decoded one to be different
        guard try expected.serializedData() == bytes else {
            throw Kit.SendVerificationError.notReproducible
        }
    }

    /// Decodes the bytes about to be signed. They must carry exactly `memo` and equal `nodeRaw` in everything else.
    static func verifiedMemoRawData(bytes: Data, nodeRaw: Protocol_Transaction.raw, memo: Data) throws -> Protocol_Transaction.raw {
        let decoded = try Protocol_Transaction.raw(serializedBytes: bytes)

        guard decoded.data == memo else {
            throw Kit.SendVerificationError.memoMismatch
        }

        var stripped = decoded
        stripped.data = Data()

        let strippedBytes = try stripped.serializedData()
        let nodeBytes = try nodeRaw.serializedData()
        let decodedBytes = try decoded.serializedData()

        guard stripped == nodeRaw, strippedBytes == nodeBytes, decodedBytes == bytes else {
            throw Kit.SendVerificationError.notReproducible
        }

        return decoded
    }

    /// Whether the serialised transaction begins with field 1 (`raw_data`) holding exactly the given bytes
    static func carries(rawData: Data, in transactionData: Data) -> Bool {
        var prefix = Data([0x0A])
        var length = rawData.count

        while length >= 0x80 {
            prefix.append(UInt8(length & 0x7F) | 0x80)
            length >>= 7
        }

        prefix.append(UInt8(length))

        return transactionData.starts(with: prefix + rawData)
    }
}
