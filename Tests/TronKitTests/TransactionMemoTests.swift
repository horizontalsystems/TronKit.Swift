import CryptoKit
import Foundation
import SwiftProtobuf
@testable import TronKit
import XCTest

final class TransactionMemoTests: XCTestCase {
    private let memo = Data("=:r:thor1recipient:0/1/0".utf8)
    private let privateKey = Data(repeating: 1, count: 32)
    private let feeLimit = 30_000_000

    // MARK: - Send

    func testMemoIsInSignedBytesForTransfer() async throws {
        try await assertMemoIsSigned(contract: transfer(), nodeFeeLimit: 0)
    }

    func testMemoIsInSignedBytesForTrc20() async throws {
        try await assertMemoIsSigned(contract: trc20Transfer(), nodeFeeLimit: Int64(feeLimit))
    }

    func testNoMemoBroadcastIsUnchanged() async throws {
        for (contract, nodeFeeLimit) in try [(transfer() as SupportedContract, Int64(0)), (trc20Transfer(), Int64(feeLimit))] {
            let nodeRaw = try nodeRaw(contract: contract, feeLimit: nodeFeeLimit)

            try await assertSentAsIs(nodeRaw: nodeRaw, contract: contract)
        }
    }

    func testNodeDataIsRefused() async throws {
        let contract = try transfer()
        var nodeRaw = try nodeRaw(contract: contract)
        nodeRaw.data = memo

        for requested in [nil, memo] {
            await assertRefused(nodeRaw: nodeRaw, contract: contract, memo: requested) {
                $0 as? Kit.SendVerificationError == .unexpectedData
            }
        }
    }

    func testMismatchedReplyIsRefused() async throws {
        let contract = try transfer()
        let raw = try nodeRaw(contract: contract)

        var wrongType = raw
        wrongType.contract[0].type = .transferAssetContract
        await assertRefused(nodeRaw: wrongType, contract: contract, memo: memo) { $0 as? Kit.SendVerificationError == .contractTypeMismatch }

        var wrongFeeLimit = raw
        wrongFeeLimit.feeLimit = 1
        await assertRefused(nodeRaw: wrongFeeLimit, contract: contract, memo: memo) { $0 as? Kit.SendVerificationError == .feeLimitMismatch }

        let trc20Contract = try trc20Transfer()
        let wrongTrc20FeeLimit = try nodeRaw(contract: trc20Contract, feeLimit: Int64(feeLimit) + 1)
        await assertRefused(nodeRaw: wrongTrc20FeeLimit, contract: trc20Contract, memo: memo) { $0 as? Kit.SendVerificationError == .feeLimitMismatch }

        let withUnknownField = try rawWithUnknownField(raw)
        await assertRefused(nodeRaw: withUnknownField, contract: contract, memo: memo) { $0 as? Kit.SendVerificationError == .unexpectedField }

        var paddedProvider = raw
        paddedProvider.contract[0].provider = Data(repeating: 0, count: 1000)

        var withContractName = raw
        withContractName.contract[0].contractName = Data([1])

        var unknownInContract = raw
        unknownInContract.contract[0] = try Protocol_Transaction.Contract(serializedBytes: raw.contract[0].serializedData() + unknownField)

        var unknownInParameter = raw
        unknownInParameter.contract[0].parameter = try Google_Protobuf_Any(serializedBytes: raw.contract[0].parameter.serializedData() + unknownField)

        var withRefBlockNum = raw
        withRefBlockNum.refBlockNum = 1

        for padded in [paddedProvider, withContractName, unknownInContract, unknownInParameter, withRefBlockNum] {
            XCTAssertGreaterThan(try padded.serializedData().count, try raw.serializedData().count)
            await assertRefused(nodeRaw: padded, contract: contract, memo: memo) { $0 as? Kit.SendVerificationError == .unexpectedField }
        }

        var shortReference = raw
        shortReference.refBlockBytes = Data([1])
        await assertRefused(nodeRaw: shortReference, contract: contract, memo: memo) { $0 as? Kit.SendVerificationError == .malformedReference }

        let otherRecipient = try nodeRaw(contract: transfer(to: 9))
        await assertRefused(nodeRaw: otherRecipient, contract: contract, memo: memo) {
            guard case Kit.SendError.abnormalSend = $0 else { return false }
            return true
        }
    }

    func testFarExpirationIsRefused() throws {
        let contract = try transfer()
        let raw = try nodeRaw(contract: contract)
        let bytes = try raw.serializedData()
        let expiration = Date(timeIntervalSince1970: Double(raw.expiration) / 1000)

        XCTAssertNoThrow(try TransactionSender.verifyNodeTransaction(
            raw: raw, bytes: bytes, contract: contract, feeLimit: nil, now: expiration.addingTimeInterval(-59 * 60)
        ))
        XCTAssertThrowsError(try TransactionSender.verifyNodeTransaction(
            raw: raw, bytes: bytes, contract: contract, feeLimit: nil, now: expiration.addingTimeInterval(-2 * 60 * 60)
        )) {
            XCTAssertEqual($0 as? Kit.SendVerificationError, .expirationTooFar)
        }
    }

    func testNoMemoSkipsFullVerification() async throws {
        let contract = try transfer()
        let raw = try nodeRaw(contract: contract)

        var withFeeLimit = raw
        withFeeLimit.feeLimit = 1
        try await assertSentAsIs(nodeRaw: withFeeLimit, contract: contract)
        try await assertSentAsIs(nodeRaw: rawWithUnknownField(raw), contract: contract)
    }

    func testEmptyMemoIsRefused() async throws {
        let contract = try transfer()
        let provider = try RecordingNodeProvider(response: response(nodeRaw: nodeRaw(contract: contract)))

        do {
            _ = try await send(contract: contract, memo: Data(), provider: provider)
            XCTFail("no error")
        } catch Kit.SendError.invalidParameter {
        } catch {
            XCTFail("unexpected error \(error)")
        }

        XCTAssertEqual(provider.createCount, 0)
        XCTAssertTrue(provider.broadcasts.isEmpty)
    }

    func testVerifiedMemoRawDataRejectsTamperedBytes() throws {
        let nodeRaw = try nodeRaw(contract: transfer())
        var memoRaw = nodeRaw
        memoRaw.data = memo

        XCTAssertEqual(try TransactionSender.verifiedMemoRawData(bytes: memoRaw.serializedData(), nodeRaw: nodeRaw, memo: memo), memoRaw)

        var otherMemo = memoRaw
        otherMemo.data = memo + [0]
        XCTAssertThrowsError(try TransactionSender.verifiedMemoRawData(bytes: otherMemo.serializedData(), nodeRaw: nodeRaw, memo: memo)) {
            XCTAssertEqual($0 as? Kit.SendVerificationError, .memoMismatch)
        }

        var otherExpiration = memoRaw
        otherExpiration.expiration += 1
        XCTAssertThrowsError(try TransactionSender.verifiedMemoRawData(bytes: otherExpiration.serializedData(), nodeRaw: nodeRaw, memo: memo)) {
            XCTAssertEqual($0 as? Kit.SendVerificationError, .notReproducible)
        }
    }

    // MARK: - Fees

    func testMemoBytesAreInBandwidth() async throws {
        let provider = try feeProvider().0

        for contract in try [transfer() as SupportedContract, trc20Transfer()] {
            var raw = try nodeRaw(contract: contract)
            let size = try signedSize(raw)
            raw.data = memo
            let memoSize = try signedSize(raw)

            let points = try await bandwidthPoints(provider.estimateFee(contract: contract))
            let memoPoints = try await bandwidthPoints(provider.estimateFee(contract: contract, memo: memo))

            XCTAssertGreaterThanOrEqual(memoSize - size, memo.count + 2)
            XCTAssertEqual(memoPoints - points, memoSize - size)
        }
    }

    func testMemoFeeComesFromChainParameter() async throws {
        let (provider, storage) = try feeProvider()
        let contract = try transfer()

        let defaultFees = try await provider.estimateFee(contract: contract, memo: memo)
        XCTAssertEqual(memoFees(defaultFees), [1_000_000])

        try storage.saveChainParameter(key: "getMemoFee", value: 2_000_000)
        let seededFees = try await provider.estimateFee(contract: contract, memo: memo)
        XCTAssertEqual(memoFees(seededFees), [2_000_000])

        let fees = try await provider.estimateFee(contract: contract)
        let expectedPoints = try signedSize(nodeRaw(contract: contract)) + 64
        XCTAssertEqual(fees.count, 1)
        XCTAssertEqual(try bandwidthPoints(fees), expectedPoints)
    }

    func testMemoFeeOnInactiveRecipient() async throws {
        let fees = try await feeProvider(account: nil).0.estimateFee(contract: transfer(), memo: memo)

        guard fees.count == 3,
              case .bandwidth(points: 100, price: 1000) = fees[0],
              case .accountActivation(amount: 1_000_000) = fees[1],
              case .memo(amount: 1_000_000) = fees[2]
        else {
            return XCTFail("unexpected fees \(fees)")
        }
    }

    func testEmptyMemoEstimateThrows() async throws {
        do {
            _ = try await feeProvider().0.estimateFee(contract: transfer(), memo: Data())
            XCTFail("no error")
        } catch FeeProvider.FeeError.invalidValue {
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    // MARK: - assertions

    private func assertMemoIsSigned(contract: SupportedContract, nodeFeeLimit: Int64, line: UInt = #line) async throws {
        let nodeRaw = try nodeRaw(contract: contract, feeLimit: nodeFeeLimit)
        let nodeResponse = try response(nodeRaw: nodeRaw)
        let provider = RecordingNodeProvider(response: nodeResponse)

        let result = try await send(contract: contract, memo: memo, provider: provider)

        XCTAssertEqual(provider.broadcasts.count, 1, line: line)
        let transaction = try Protocol_Transaction(serializedBytes: XCTUnwrap(provider.broadcasts.first, line: line))

        XCTAssertEqual(transaction.rawData.data, memo, line: line)
        var stripped = transaction.rawData
        stripped.data = Data()
        XCTAssertEqual(stripped, nodeRaw, line: line)

        XCTAssertEqual(result.rawDataHex, try transaction.rawData.serializedData(), line: line)
        XCTAssertEqual(result.txID, Data(SHA256.hash(data: result.rawDataHex)), line: line)
        XCTAssertNotEqual(result.txID, nodeResponse.txID, line: line)
        XCTAssertEqual(result.rawDataMap["data"] as? String, memo.hs.hex, line: line)
        XCTAssertEqual(transaction.signature, try [Signer.sign(hash: result.txID, privateKey: privateKey)], line: line)
    }

    private func assertSentAsIs(nodeRaw: Protocol_Transaction.raw, contract: SupportedContract, line: UInt = #line) async throws {
        let nodeResponse = try response(nodeRaw: nodeRaw)
        let provider = RecordingNodeProvider(response: nodeResponse)

        let result = try await send(contract: contract, memo: nil, provider: provider)

        var expected = Protocol_Transaction()
        expected.rawData = nodeRaw
        expected.signature = try [Signer.sign(hash: nodeResponse.txID, privateKey: privateKey)]

        XCTAssertEqual(provider.broadcasts, try [expected.serializedData()], line: line)
        XCTAssertEqual(result.txID, nodeResponse.txID, line: line)
        XCTAssertEqual(result.rawDataHex, nodeResponse.rawDataHex, line: line)
    }

    private func assertRefused(
        nodeRaw: Protocol_Transaction.raw, contract: SupportedContract, memo: Data?, line: UInt = #line, isExpected: (Error) -> Bool
    ) async {
        do {
            let provider = try RecordingNodeProvider(response: response(nodeRaw: nodeRaw))

            do {
                _ = try await send(contract: contract, memo: memo, provider: provider)
                XCTFail("no error", line: line)
            } catch {
                XCTAssertTrue(isExpected(error), "unexpected error \(error)", line: line)
            }

            XCTAssertEqual(provider.createCount, 1, line: line)
            XCTAssertTrue(provider.broadcasts.isEmpty, line: line)
        } catch {
            XCTFail("invalid fixture \(error)", line: line)
        }
    }

    // MARK: - helpers

    private func send(contract: Contract, memo: Data?, provider: RecordingNodeProvider) async throws -> CreatedTransactionResponse {
        try await TransactionSender(nodeApiProvider: provider).sendTransaction(
            contract: contract, signer: Signer.instance(privateKey: privateKey), feeLimit: feeLimit, memo: memo
        )
    }

    private func address(_ byte: UInt8) throws -> Address {
        try Address(raw: [0x41] + Data(repeating: byte, count: 20))
    }

    private func transfer(to recipient: UInt8 = 2) throws -> TransferContract {
        try TransferContract(amount: 1_500_000, ownerAddress: address(1), toAddress: address(recipient))
    }

    private func trc20Transfer() throws -> TriggerSmartContract {
        let method = try TransferMethod(to: address(2), value: 1_500_000)

        return try TriggerSmartContract(
            data: method.encodedABI().hs.hex, ownerAddress: address(1), contractAddress: address(3),
            callValue: nil, callTokenValue: nil, tokenId: nil,
            functionSelector: TransferMethod.methodSignature,
            parameter: ContractMethodHelper.encodedABI(methodId: Data(), arguments: method.arguments).hs.hex
        )
    }

    private func nodeRaw(contract: SupportedContract, feeLimit: Int64 = 0) throws -> Protocol_Transaction.raw {
        var message = Protocol_Transaction.Contract()
        message.type = contract.protoContractType
        message.parameter = try Google_Protobuf_Any(message: contract.protoMessage)

        var raw = Protocol_Transaction.raw()
        raw.contract = [message]
        raw.refBlockBytes = Data([0x0A, 0xDD])
        raw.refBlockHash = Data([0x6C, 0x27, 0x63, 0xAB, 0xAD, 0xF9, 0xED, 0x29])
        raw.expiration = 1_700_000_060_000
        raw.timestamp = 1_700_000_000_000
        raw.feeLimit = feeLimit

        // Decoded, as the kit gets it: SwiftProtobuf holds a packed `Any` and a decoded one to be different
        return try Protocol_Transaction.raw(serializedBytes: raw.serializedData())
    }

    /// Field 100, a varint of 1
    private let unknownField = Data([0xA0, 0x06, 0x01])

    private func rawWithUnknownField(_ raw: Protocol_Transaction.raw) throws -> Protocol_Transaction.raw {
        try Protocol_Transaction.raw(serializedBytes: raw.serializedData() + unknownField)
    }

    private func response(nodeRaw: Protocol_Transaction.raw) throws -> CreatedTransactionResponse {
        let bytes = try nodeRaw.serializedData()

        return try CreatedTransactionResponse(JSON: [
            "visible": false,
            "txID": Data(SHA256.hash(data: bytes)).hs.hex,
            "raw_data_hex": bytes.hs.hex,
            "raw_data": [
                "contract": [[String: Any]](), "ref_block_bytes": nodeRaw.refBlockBytes.hs.hex, "ref_block_hash": nodeRaw.refBlockHash.hs.hex,
                "expiration": Int(nodeRaw.expiration), "fee_limit": Int(nodeRaw.feeLimit), "timestamp": Int(nodeRaw.timestamp),
            ] as [String: Any],
        ])
    }

    private func signedSize(_ raw: Protocol_Transaction.raw) throws -> Int {
        var transaction = Protocol_Transaction()
        transaction.rawData = raw
        transaction.signature = [Data(repeating: 0, count: 65)]
        return try transaction.serializedData().count
    }

    private func feeProvider(account: NodeAccountResponse? = NodeAccountResponse(balance: 1)) throws -> (FeeProvider, SyncerStorage) {
        let database = try TestDatabase()
        let storage = try SyncerStorage(databaseDirectoryUrl: database.directory, databaseFileName: database.fileName)
        let nodeProvider = RecordingNodeProvider(account: account)
        let provider = FeeProvider(
            rpcApiProvider: FakeNodeProvider(intResult: 100),
            nodeApiProvider: nodeProvider,
            chainParameterManager: ChainParameterManager(nodeApiProvider: nodeProvider, storage: storage)
        )
        return (provider, storage)
    }

    private func bandwidthPoints(_ fees: [Fee]) throws -> Int {
        try XCTUnwrap(fees.compactMap { fee -> Int? in
            guard case let .bandwidth(points, _) = fee else { return nil }
            return points
        }.first)
    }

    private func memoFees(_ fees: [Fee]) -> [Int] {
        fees.compactMap { fee in
            guard case let .memo(amount) = fee else { return nil }
            return amount
        }
    }
}

/// Answers a create call with `response` and records what is broadcast
private final class RecordingNodeProvider: INodeApiProvider {
    private struct UnexpectedCall: Error {}

    private let response: CreatedTransactionResponse?
    private let account: NodeAccountResponse?
    private(set) var createCount = 0
    private(set) var broadcasts = [Data]()

    init(response: CreatedTransactionResponse? = nil, account: NodeAccountResponse? = nil) {
        self.response = response
        self.account = account
    }

    private func created() throws -> CreatedTransactionResponse {
        createCount += 1

        guard let response else {
            throw UnexpectedCall()
        }

        return response
    }

    func fetchAccount(address _: String) async throws -> NodeAccountResponse? {
        account
    }

    func fetchChainParameters() async throws -> [ChainParameterResponse] {
        throw UnexpectedCall()
    }

    func createTransaction(ownerAddress _: String, toAddress _: String, amount _: Int) async throws -> CreatedTransactionResponse {
        try created()
    }

    func triggerSmartContract(
        ownerAddress _: String, contractAddress _: String, functionSelector _: String, parameter _: String,
        callValue _: Int?, callTokenValue _: Int?, tokenId _: Int?, feeLimit _: Int
    ) async throws -> CreatedTransactionResponse {
        try created()
    }

    func broadcastTransaction(hexData: Data) async throws {
        broadcasts.append(hexData)
    }

    func broadcastTransaction(createdTransaction _: CreatedTransactionResponse, signature _: Data) async throws {
        throw UnexpectedCall()
    }

    func estimateEnergy(ownerAddress _: String, contractAddress _: String, functionSelector _: String, parameter _: String) async throws -> Int {
        throw UnexpectedCall()
    }
}
