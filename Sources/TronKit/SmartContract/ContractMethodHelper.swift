import BigInt
import Foundation
import HsCryptoKit
import HsExtensions

public class ContractMethodHelper {
    public struct DynamicStructParameter {
        let arguments: [Any]

        public init(_ arguments: [Any]) {
            self.arguments = arguments
        }
    }

    public struct StaticStructParameter {
        let arguments: [Any]

        public init(_ arguments: [Any]) {
            self.arguments = arguments
        }
    }

    public static func encodedABI(methodId: Data, arguments: [Any]) -> Data {
        var data = methodId
        var arraysData = Data()

        for argument in arguments {
            switch argument {
            case let argument as BigUInt:
                data += pad(data: argument.serialize())
            case let argument as String:
                data += pad(data: argument.hs.hexData ?? Data())
            case let argument as Address:
                data += pad(data: argument.nonPrefixed)
            case let argument as [Address]:
                data += pad(data: BigUInt(arguments.count * 32 + arraysData.count).serialize())
                arraysData += encode(array: argument.map(\.raw))
            case let argument as Data:
                data += pad(data: BigUInt(arguments.count * 32 + arraysData.count).serialize())
                arraysData += pad(data: BigUInt(argument.count).serialize()) + argument
            default:
                ()
            }
        }

        return data + arraysData
    }

    public class func decodeABI(inputArguments: Data, argumentTypes: [Any]) throws -> [Any] {
        // A zero-based copy: the caller can pass a slice
        let inputArguments = Data(inputArguments)
        var position = 0
        var parsedArguments = [Any]()

        for type in argumentTypes {
            switch type {
            case is BigUInt.Type:
                try parsedArguments.append(BigUInt(slice(inputArguments, at: position, count: 32)))
                position += 32

            case is [BigUInt].Type:
                let arrayPosition = try int(inputArguments, at: position)
                let array = try parseWords(startPosition: arrayPosition, inputArguments: inputArguments).map { BigUInt($0) }
                parsedArguments.append(array)
                position += 32

            case is Address.Type:
                try parsedArguments.append(Address(raw: slice(inputArguments, at: position, count: 32)))
                position += 32

            case is [Address].Type:
                let arrayPosition = try int(inputArguments, at: position)
                let array = try parseWords(startPosition: arrayPosition, inputArguments: inputArguments).map { try Address(raw: $0) }
                parsedArguments.append(array)
                position += 32

            case is Data.Type:
                let dataPosition = try int(inputArguments, at: position)
                let data: Data = try parseData(startPosition: dataPosition, inputArguments: inputArguments)
                parsedArguments.append(data)
                position += 32

            case is [Data].Type:
                let dataPosition = try int(inputArguments, at: position)
                let data = try parseWords(startPosition: dataPosition, inputArguments: inputArguments)
                parsedArguments.append(data)
                position += 32

            case let object as DynamicStructParameter:
                let argumentsPosition = try int(inputArguments, at: position)
                let data: [Any] = try decodeABI(inputArguments: suffix(inputArguments, from: argumentsPosition), argumentTypes: object.arguments)
                parsedArguments.append(data)
                position += 32

            case let object as StaticStructParameter:
                let data: [Any] = try decodeABI(inputArguments: suffix(inputArguments, from: position), argumentTypes: object.arguments)
                parsedArguments.append(data)
                position += 32 * object.arguments.count

            default: ()
            }
        }

        return parsedArguments
    }

    public static func methodId(signature: String) -> Data {
        Crypto.sha3(Data(signature.utf8))[0 ... 3]
    }

    /// A zero-based copy of `count` bytes; throws when the range is outside the data
    private static func slice(_ data: Data, at position: Int, count: Int) throws -> Data {
        guard position >= 0, count >= 0, position <= data.count, count <= data.count - position else {
            throw ContractMethodFactories.DecodeError.invalidABI
        }

        return Data(data.dropFirst(position).prefix(count))
    }

    private static func suffix(_ data: Data, from position: Int) throws -> Data {
        try slice(data, at: position, count: data.count - position)
    }

    /// The 32-byte word at `position`; throws when it does not fit `Int`
    private static func int(_ data: Data, at position: Int) throws -> Int {
        guard let value = try Int(exactly: BigUInt(slice(data, at: position, count: 32))) else {
            throw ContractMethodFactories.DecodeError.invalidABI
        }

        return value
    }

    /// The 32-byte elements of the array whose length word is at `position`
    private static func parseWords(startPosition position: Int, inputArguments data: Data) throws -> [Data] {
        let size = try int(data, at: position)
        let start = position + 32

        guard size <= (data.count - start) / 32 else {
            throw ContractMethodFactories.DecodeError.invalidABI
        }

        return try (0 ..< size).map { try slice(data, at: start + 32 * $0, count: 32) }
    }

    private static func parseData(startPosition position: Int, inputArguments data: Data) throws -> Data {
        let size = try int(data, at: position)
        return try slice(data, at: position + 32, count: size)
    }

    private static func encode(array: [Data]) -> Data {
        var data = pad(data: BigUInt(array.count).serialize())

        for item in array {
            data += pad(data: item)
        }

        return data
    }

    private static func pad(data: Data) -> Data {
        Data(repeating: 0, count: max(0, 32 - data.count)) + data
    }
}
