import BigInt
import Foundation
import HdWalletKit
import HsCryptoKit
import HsToolKit

public class Signer {
    private let privateKey: Data

    init(privateKey: Data) {
        self.privateKey = privateKey
    }

    func signature(hash: Data) throws -> Data {
        try Crypto.ellipticSign(hash, privateKey: privateKey)
    }
}

public extension Signer {
    static func instance(seed: Data) throws -> Signer {
        try Signer(privateKey: privateKey(seed: seed))
    }

    static func instance(privateKey: Data) throws -> Signer {
        try validate(privateKey: privateKey)
        return Signer(privateKey: privateKey)
    }

    static func address(seed: Data) throws -> Address {
        try address(privateKey: privateKey(seed: seed))
    }

    static func address(privateKey: Data) throws -> Address {
        try validate(privateKey: privateKey)

        let publicKey = Data(Crypto.publicKey(privateKey: privateKey, compressed: false).dropFirst())
        return try Address(raw: [0x41] + Data(Crypto.sha3(publicKey).suffix(20)))
    }

    static func privateKey(string: String) throws -> Data {
        guard let data = string.hs.hexData else {
            throw PrivateKeyValidationError.invalidDataString
        }

        try validate(privateKey: data)
        return data
    }

    static func privateKey(seed: Data) throws -> Data {
        let hdWallet = HDWallet(seed: seed, coinType: 195, xPrivKey: HDExtendedKeyVersion.xprv.rawValue)
        return try hdWallet.privateKey(account: 0, index: 0, chain: .external).raw
    }

    static func sign(hash: Data, privateKey: Data) throws -> Data {
        try validate(privateKey: privateKey)

        guard hash.count == 32 else {
            throw PrivateKeyValidationError.invalidDataLength
        }

        return try Crypto.ellipticSign(hash, privateKey: privateKey)
    }

    /// HsCryptoKit traps on a key of another length
    private static func validate(privateKey: Data) throws {
        guard privateKey.count == 32 else {
            throw PrivateKeyValidationError.invalidDataLength
        }
    }
}

public extension Signer {
    enum PrivateKeyValidationError: Error {
        case invalidDataString
        case invalidDataLength
    }
}
