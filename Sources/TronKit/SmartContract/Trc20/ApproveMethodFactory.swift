import BigInt
import Foundation

class ApproveMethodFactory: IContractMethodFactory {
    let methodId: Data = ContractMethodHelper.methodId(signature: ApproveMethod.methodSignature)

    func createMethod(inputArguments: Data) throws -> ContractMethod {
        let data = Data(inputArguments)

        guard data.count >= 64 else {
            throw ContractMethodFactories.DecodeError.invalidABI
        }

        let spender = try Address(raw: data[12 ..< 32])
        let value = BigUInt(data[32 ..< 64])

        return ApproveMethod(spender: spender, value: value)
    }
}
