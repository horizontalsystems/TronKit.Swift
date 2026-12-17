import BigInt
import Foundation
@testable import TronKit
import XCTest

final class ContractDecodingTests: XCTestCase {
    private let hello = Data("Hello".utf8)

    // MARK: - Data

    func testValidString() throws {
        XCTAssertEqual(try decodeData(encodedHello), hello)
    }

    func testSliceInput() throws {
        let slice = (Data([0xFF, 0xFF]) + encodedHello).dropFirst(2)

        XCTAssertEqual(try decodeData(slice), hello)
    }

    func testTruncatedInputThrows() {
        XCTAssertThrowsError(try decodeData(Data()))
        XCTAssertThrowsError(try decodeData(Data(repeating: 0, count: 31)))
    }

    func testOffsetOutsideTheDataThrows() {
        XCTAssertThrowsError(try decodeData(word(1000) + word(5) + hello))
        XCTAssertThrowsError(try decodeData(word(BigUInt(1) << 255) + word(5) + hello))
    }

    func testLengthPastTheEndThrows() {
        XCTAssertThrowsError(try decodeData(word(32) + word(6) + hello))
        XCTAssertThrowsError(try decodeData(word(32) + word(BigUInt(Int.max)) + hello))
    }

    // MARK: - Arrays

    func testHugeArraySizeThrows() {
        let data = word(32) + word(BigUInt(Int.max)) + word(1)

        XCTAssertThrowsError(try ContractMethodHelper.decodeABI(inputArguments: data, argumentTypes: [[BigUInt].self]))
        XCTAssertThrowsError(try ContractMethodHelper.decodeABI(inputArguments: data, argumentTypes: [[Address].self]))
        XCTAssertThrowsError(try ContractMethodHelper.decodeABI(inputArguments: data, argumentTypes: [[Data].self]))
    }

    // MARK: - Factories

    func testTransferFactoryArgumentLength() throws {
        let factory = TransferMethodFactory()

        XCTAssertThrowsError(try factory.createMethod(inputArguments: Data()))
        XCTAssertThrowsError(try factory.createMethod(inputArguments: addressAndValue.prefix(63)))

        let method = try XCTUnwrap(factory.createMethod(inputArguments: addressAndValue) as? TransferMethod)
        XCTAssertEqual(method.to, try Address(raw: Data(repeating: 1, count: 20)))
        XCTAssertEqual(method.value, 7)
    }

    func testApproveFactoryArgumentLength() throws {
        let factory = ApproveMethodFactory()

        XCTAssertThrowsError(try factory.createMethod(inputArguments: Data()))
        XCTAssertThrowsError(try factory.createMethod(inputArguments: addressAndValue.prefix(63)))

        let method = try XCTUnwrap(factory.createMethod(inputArguments: addressAndValue) as? ApproveMethod)
        XCTAssertEqual(method.spender, try Address(raw: Data(repeating: 1, count: 20)))
        XCTAssertEqual(method.value, 7)
    }

    // MARK: - helpers

    private var encodedHello: Data {
        word(32) + word(5) + hello + Data(repeating: 0, count: 27)
    }

    private var addressAndValue: Data {
        Data(repeating: 0, count: 12) + Data(repeating: 1, count: 20) + word(7)
    }

    private func decodeData(_ input: Data) throws -> Data? {
        try ContractMethodHelper.decodeABI(inputArguments: input, argumentTypes: [Data.self]).first as? Data
    }

    private func word(_ value: BigUInt) -> Data {
        let bytes = value.serialize()
        return Data(repeating: 0, count: 32 - bytes.count) + bytes
    }
}
