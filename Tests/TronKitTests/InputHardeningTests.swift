import BigInt
import Foundation
@testable import TronKit
import XCTest

final class InputHardeningTests: XCTestCase {
    // MARK: - Address

    func testEmptyAddressThrows() {
        XCTAssertThrowsError(try Address(raw: Data())) { error in
            guard case Address.ValidationError.invalidAddressLength = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }

    func testAddressFromSlice() throws {
        let raw = Data([0x41]) + Data(repeating: 1, count: 20)
        let slice = (Data([0xFF, 0xFF]) + raw).dropFirst(2)

        XCTAssertEqual(try Address(raw: slice).raw, raw)
    }

    // MARK: - Replies

    func testContractsMapGivenAsStringIsIgnored() {
        let transaction = Transaction(hash: Data([0xA1]), timestamp: 1, isFailed: false, confirmed: true, contractsMap: "contract")

        XCTAssertNil(transaction.contractsRaw)
        XCTAssertNil(transaction.contract)
    }

    func testNegativeBalanceOfHistoryProviderThrows() {
        XCTAssertThrowsError(try AccountInfoResponse(JSON: ["balance": -1]))
    }

    func testNegativeBalanceOfNodeIsAskedFromNextNode() async throws {
        let node1 = try RpcNode(url: XCTUnwrap(URL(string: "https://node1.example")))
        let node2 = try RpcNode(url: XCTUnwrap(URL(string: "https://node2.example")))
        let transport = FakeTransport([
            node1.url: [.success(["balance": -1])],
            node2.url: [.success(["balance": 5])],
        ])
        let provider = TronNodeProvider(nodes: [node1, node2], transport: transport, health: RpcNodeHealth(now: Date.init))

        let account = try await provider.fetchAccount(address: "address")

        XCTAssertEqual(account?.balance, 5)
    }

    // MARK: - Fees

    func testEnergyFeeOverflowThrows() async throws {
        let contract = try triggerContract()

        try await assertInvalidValue(provider: feeProvider(energy: .max).0, contract: contract)
    }

    func testFeeTotalOverflowThrows() async throws {
        let (provider, storage) = try feeProvider(energy: .max)
        try storage.saveChainParameter(key: "getEnergyFee", value: 1)

        try await assertInvalidValue(provider: provider, contract: triggerContract())
    }

    func testZeroTransactionFee() async throws {
        let (provider, storage) = try feeProvider(energy: 1)
        try storage.saveChainParameter(key: "getTransactionFee", value: 0)
        let address = try Address(raw: Data(repeating: 1, count: 20))

        let fees = try await provider.estimateFee(contract: TransferContract(amount: 1, ownerAddress: address, toAddress: address))

        guard case let .bandwidth(points, price) = fees.first else {
            return XCTFail("unexpected fees \(fees)")
        }
        XCTAssertEqual(points, 0)
        XCTAssertEqual(price, 0)
    }

    func testNonHexContractDataThrows() async throws {
        let contract = try triggerContract(data: "not hex")

        try await assertInvalidValue(provider: feeProvider(energy: 1).0, contract: contract)
        XCTAssertThrowsError(try contract.protoMessage)
    }

    func testNegativeCallValueThrows() async throws {
        try await assertInvalidValue(provider: feeProvider(energy: 1).0, contract: triggerContract(callValue: -1))
    }

    // MARK: - Cursor

    func testMinTimestampSaturates() {
        XCTAssertEqual(TransactionSyncer.minTimestamp(after: 100), 101)
        XCTAssertEqual(TransactionSyncer.minTimestamp(after: .max), .max)
    }

    func testCursorSkipsTimestampsOutsideTheRange() {
        let now = 1_700_000_000_000

        XCTAssertEqual(TransactionSyncer.cursor(timestamps: [now - 2, now - 1], now: now), now - 1)
        XCTAssertEqual(TransactionSyncer.cursor(timestamps: [now - 2, .max, -1], now: now), now - 2)
        XCTAssertEqual(TransactionSyncer.cursor(timestamps: [now - 2, now + 25 * 60 * 60 * 1000], now: now), now - 2)
        XCTAssertNil(TransactionSyncer.cursor(timestamps: [.max, -1], now: now))
        XCTAssertNil(TransactionSyncer.cursor(timestamps: [], now: now))
    }

    // MARK: - Signer

    func testPrivateKeyOfWrongLengthThrows() {
        let privateKey = Data(repeating: 1, count: 31)

        XCTAssertThrowsError(try Signer.instance(privateKey: privateKey))
        XCTAssertThrowsError(try Signer.address(privateKey: privateKey))
        XCTAssertThrowsError(try Signer.sign(hash: Data(repeating: 1, count: 32), privateKey: privateKey))
    }

    // MARK: - helpers

    private func feeProvider(energy: Int) throws -> (FeeProvider, SyncerStorage) {
        let database = try TestDatabase()
        let storage = try SyncerStorage(databaseDirectoryUrl: database.directory, databaseFileName: database.fileName)
        let nodeProvider = FakeNodeProvider(intResult: energy)
        let provider = FeeProvider(
            rpcApiProvider: nodeProvider,
            nodeApiProvider: nodeProvider,
            chainParameterManager: ChainParameterManager(nodeApiProvider: nodeProvider, storage: storage)
        )
        return (provider, storage)
    }

    private func triggerContract(data: String = "a9059cbb", callValue: Int? = nil) throws -> TriggerSmartContract {
        let address = try Address(raw: Data(repeating: 1, count: 20))

        return TriggerSmartContract(
            data: data, ownerAddress: address, contractAddress: address,
            callValue: callValue, callTokenValue: nil, tokenId: nil, functionSelector: nil, parameter: nil
        )
    }

    private func assertInvalidValue(provider: FeeProvider, contract: Contract, line: UInt = #line) async {
        do {
            _ = try await provider.estimateFee(contract: contract)
            XCTFail("no error", line: line)
        } catch FeeProvider.FeeError.invalidValue {
        } catch {
            XCTFail("unexpected error \(error)", line: line)
        }
    }
}
