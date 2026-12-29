import CryptoKit
import Foundation
import HsCryptoKit
import SwiftProtobuf
@testable import TronKit
import XCTest

final class ExternalSignerTests: XCTestCase {
    private let privateKeys = [
        Data(repeating: 1, count: 32),
        Data(repeating: 0, count: 31) + Data([0x07]),
        Data((1 ... 32).map { UInt8($0 * 7 % 251) }),
    ]

    private let memo = Data("=:r:thor1recipient:0/1/0".utf8)
    private let feeLimit = 30_000_000

    // MARK: - Parity with the private-key signer

    func testSendIsByteIdenticalToPrivateKeySigner() async throws {
        for privateKey in privateKeys {
            for (contract, nodeFeeLimit) in try [(transfer() as SupportedContract, Int64(0)), (trc20Transfer(), Int64(feeLimit))] {
                for memo in [nil, memo] {
                    let nodeResponse = try response(nodeRaw: nodeRaw(contract: contract, feeLimit: nodeFeeLimit))

                    let external = try await broadcasts(contract: contract, memo: memo, response: nodeResponse, signer: KeySigner(privateKey: privateKey))
                    let current = try await broadcasts(contract: contract, memo: memo, response: nodeResponse, signer: Signer.instance(privateKey: privateKey))

                    XCTAssertEqual(external.count, 1)
                    XCTAssertEqual(external, current)

                    let transaction = try Protocol_Transaction(serializedBytes: XCTUnwrap(external.first))
                    let hash = try Data(SHA256.hash(data: transaction.rawData.serializedData()))

                    XCTAssertEqual(transaction.rawData.data, memo ?? Data())
                    XCTAssertEqual(transaction.signature, try [Signer.sign(hash: hash, privateKey: privateKey)])
                }
            }
        }
    }

    func testCreatedTransactionIsSignedAsByPrivateKeySigner() async throws {
        for privateKey in privateKeys {
            let nodeResponse = try response(nodeRaw: nodeRaw(contract: transfer()))
            let provider = NodeProvider(response: nodeResponse)

            try await TransactionSender(nodeApiProvider: provider).broadcastTransaction(createdTransaction: nodeResponse, signer: KeySigner(privateKey: privateKey))

            XCTAssertEqual(provider.signatures, try [Signer.sign(hash: nodeResponse.txID, privateKey: privateKey)])
        }
    }

    func testSignerGetsOnlyTheHash() async throws {
        let signer = KeySigner(privateKey: privateKeys[0])
        let nodeResponse = try response(nodeRaw: nodeRaw(contract: transfer()))

        _ = try await broadcasts(contract: transfer(), memo: nil, response: nodeResponse, signer: signer)

        XCTAssertEqual(signer.digests, [nodeResponse.txID])
    }

    func testPrivateKeySignerKeepsItsValues() async throws {
        for privateKey in privateKeys {
            let signer = try Signer.instance(privateKey: privateKey)
            let digest = Data(SHA256.hash(data: privateKey))

            XCTAssertEqual(signer.publicKey, Crypto.publicKey(privateKey: privateKey, compressed: true))
            let signature = try await signer.sign(digest: digest)
            XCTAssertEqual(signature, try Crypto.ellipticSign(digest, privateKey: privateKey))
        }
    }

    // MARK: - Address

    func testAddressOfPublicKeyIsAddressOfPrivateKey() throws {
        for privateKey in privateKeys {
            let expected = try Signer.address(privateKey: privateKey)

            XCTAssertEqual(try Signer.address(publicKey: Crypto.publicKey(privateKey: privateKey, compressed: true)), expected)
            XCTAssertEqual(try Signer.address(publicKey: Crypto.publicKey(privateKey: privateKey, compressed: false)), expected)
        }
    }

    func testInvalidPublicKeyIsRefused() throws {
        let valid = Crypto.publicKey(privateKey: privateKeys[0], compressed: false)

        var offCurve = valid
        offCurve[64] ^= 1

        // No point on the curve has x = 5
        let noPoint = Data([0x02]) + Data(repeating: 0, count: 31) + Data([0x05])

        var wrongPrefix = valid
        wrongPrefix[0] = 0x05

        for publicKey in [Data(), Data(valid.dropFirst()), Data(valid.dropLast()), wrongPrefix, offCurve, noPoint, Data(repeating: 0xFF, count: 33)] {
            XCTAssertThrowsError(try Signer.address(publicKey: publicKey)) {
                XCTAssertEqual($0 as? Kit.SignError, .invalidPublicKey)
            }
        }
    }

    // MARK: - A failing signer

    func testSignerErrorIsThrownAndNothingIsSent() async {
        struct Refused: Error {}

        let signer = KeySigner(privateKey: privateKeys[0]) { _ in throw Refused() }

        await assertNothingSent(signer: signer) { $0 is Refused }
    }

    func testCancellationIsThrownAndNothingIsSent() async {
        let signer = KeySigner(privateKey: privateKeys[0]) { _ in throw CancellationError() }

        await assertNothingSent(signer: signer) { $0 is CancellationError }
    }

    func testWrongLengthSignatureIsRefused() async {
        let transforms: [@Sendable (Data) -> Data] = [
            { _ in Data() },
            { signature in signature.prefix(64) },
            { signature in signature + Data([0]) },
        ]

        for transform in transforms {
            let signer = KeySigner(privateKey: privateKeys[0], transform: transform)

            await assertNothingSent(signer: signer) { $0 as? Kit.SignError == .invalidSignatureLength }
        }
    }

    func testForeignSignatureIsRefused() async {
        let digest = Data(repeating: 9, count: 32)
        let otherKey = privateKeys[1]

        let transforms: [@Sendable (Data) throws -> Data] = [
            // Another key
            { _ in try Crypto.ellipticSign(digest, privateKey: otherKey) },
            // Another recovery id
            { Data($0.prefix(64)) + Data([$0[64] ^ 1]) },
            { Data($0.prefix(64)) + Data([4]) },
            { Data($0.prefix(64)) + Data([27]) },
            // Not a signature
            { _ in Data(repeating: 0, count: 65) },
            { _ in Data(repeating: 0xFF, count: 64) + Data([0]) },
        ]

        for transform in transforms {
            let signer = KeySigner(privateKey: privateKeys[0], transform: transform)

            await assertNothingSent(signer: signer) { $0 as? Kit.SignError == .invalidSignature }
        }

        // Its own key, another digest
        let privateKey = privateKeys[0]
        let signer = KeySigner(privateKey: privateKey) { _ in try Crypto.ellipticSign(digest, privateKey: privateKey) }

        await assertNothingSent(signer: signer) { $0 as? Kit.SignError == .invalidSignature }
    }

    func testInvalidSignerPublicKeyIsRefusedBeforeSigning() async {
        let signer = KeySigner(privateKey: privateKeys[0], publicKey: Data(repeating: 2, count: 32))

        await assertNothingSent(signer: signer) { $0 as? Kit.SignError == .invalidPublicKey }
        XCTAssertTrue(signer.digests.isEmpty)
    }

    private func assertNothingSent(signer: KeySigner, line: UInt = #line, isExpected: (Error) -> Bool) async {
        do {
            let contract = try transfer()
            let nodeResponse = try response(nodeRaw: nodeRaw(contract: contract))

            for memo in [nil, memo] {
                let provider = NodeProvider(response: nodeResponse)

                do {
                    _ = try await TransactionSender(nodeApiProvider: provider).sendTransaction(contract: contract, signer: signer, feeLimit: feeLimit, memo: memo)
                    XCTFail("no error", line: line)
                } catch {
                    XCTAssertTrue(isExpected(error), "unexpected error \(error)", line: line)
                }

                XCTAssertTrue(provider.broadcasts.isEmpty, line: line)
            }

            let provider = NodeProvider(response: nodeResponse)

            do {
                try await TransactionSender(nodeApiProvider: provider).broadcastTransaction(createdTransaction: nodeResponse, signer: signer)
                XCTFail("no error", line: line)
            } catch {
                XCTAssertTrue(isExpected(error), "unexpected error \(error)", line: line)
            }

            XCTAssertTrue(provider.signatures.isEmpty, line: line)
        } catch {
            XCTFail("invalid fixture \(error)", line: line)
        }
    }

    // MARK: - helpers

    private func broadcasts(contract: Contract, memo: Data?, response: CreatedTransactionResponse, signer: any ISigner) async throws -> [Data] {
        let provider = NodeProvider(response: response)

        _ = try await TransactionSender(nodeApiProvider: provider).sendTransaction(contract: contract, signer: signer, feeLimit: feeLimit, memo: memo)

        return provider.broadcasts
    }

    private func address(_ byte: UInt8) throws -> Address {
        try Address(raw: [0x41] + Data(repeating: byte, count: 20))
    }

    private func transfer() throws -> TransferContract {
        try TransferContract(amount: 1_500_000, ownerAddress: address(1), toAddress: address(2))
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
}

/// An `ISigner` that is not the kit's `Signer`: signs with its key, then hands the signature to `transform`
private final class KeySigner: ISigner, @unchecked Sendable {
    let publicKey: Data
    private let privateKey: Data
    private let transform: @Sendable (Data) throws -> Data
    private let lock = NSLock()
    private var _digests = [Data]()

    init(privateKey: Data, publicKey: Data? = nil, transform: @escaping @Sendable (Data) throws -> Data = { $0 }) {
        self.privateKey = privateKey
        self.publicKey = publicKey ?? Crypto.publicKey(privateKey: privateKey, compressed: true)
        self.transform = transform
    }

    var digests: [Data] {
        lock.withLock { _digests }
    }

    func sign(digest: Data) async throws -> Data {
        lock.withLock { _digests.append(digest) }

        return try transform(Crypto.ellipticSign(digest, privateKey: privateKey))
    }
}

/// Answers a create call with `response` and records what is broadcast
private final class NodeProvider: INodeApiProvider {
    private struct UnexpectedCall: Error {}

    private let response: CreatedTransactionResponse
    private(set) var broadcasts = [Data]()
    private(set) var signatures = [Data]()

    init(response: CreatedTransactionResponse) {
        self.response = response
    }

    func fetchAccount(address _: String) async throws -> NodeAccountResponse? {
        throw UnexpectedCall()
    }

    func fetchChainParameters() async throws -> [ChainParameterResponse] {
        throw UnexpectedCall()
    }

    func createTransaction(ownerAddress _: String, toAddress _: String, amount _: Int) async throws -> CreatedTransactionResponse {
        response
    }

    func triggerSmartContract(
        ownerAddress _: String, contractAddress _: String, functionSelector _: String, parameter _: String,
        callValue _: Int?, callTokenValue _: Int?, tokenId _: Int?, feeLimit _: Int
    ) async throws -> CreatedTransactionResponse {
        response
    }

    func broadcastTransaction(hexData: Data) async throws {
        broadcasts.append(hexData)
    }

    func broadcastTransaction(createdTransaction _: CreatedTransactionResponse, signature: Data) async throws {
        signatures.append(signature)
    }

    func estimateEnergy(ownerAddress _: String, contractAddress _: String, functionSelector _: String, parameter _: String) async throws -> Int {
        throw UnexpectedCall()
    }
}
