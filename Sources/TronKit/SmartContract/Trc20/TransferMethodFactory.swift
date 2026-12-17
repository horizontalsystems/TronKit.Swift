import BigInt
import Foundation

class TransferMethodFactory: IContractMethodFactory {
    let methodId: Data = ContractMethodHelper.methodId(signature: TransferMethod.methodSignature)

    func createMethod(inputArguments: Data) throws -> ContractMethod {
        let data = Data(inputArguments)

        guard data.count >= 64 else {
            throw ContractMethodFactories.DecodeError.invalidABI
        }

        let to = try Address(raw: data[12 ..< 32])
        let value = BigUInt(data[32 ..< 64])

        return TransferMethod(to: to, value: value)
    }
}
