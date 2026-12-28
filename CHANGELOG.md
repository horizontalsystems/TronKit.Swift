# Change Log

All notable changes to this project will be documented in this file.

## Current Version

### 1.11.0

- Add `ISigner`: a `Sendable` protocol with the `publicKey` it signs for and `sign(digest:) async throws`, which takes the 32-byte hash of a transaction and returns a 65-byte recoverable signature (`r`, `s`, recovery id). `Kit.send(contract:signer:feeLimit:memo:)` and `Kit.send(createdTransaction:signer:)` take `any ISigner`, so the caller can keep the private key out of the kit and out of memory between signatures. Only the hash goes to the signer.
- Nothing is broadcast when the signer throws; its error, a `CancellationError` included, is thrown as it is. Add `Kit.SignError`: a signature that is not 65 bytes, or is not a signature of the hash by the signer's public key, is refused before the broadcast.
- `Signer` conforms to `ISigner` and signs as before, so existing calls compile unchanged. `Signer.instance(seed:)` and `Signer.instance(privateKey:)` are deprecated.
- Add `Signer.address(publicKey:)` for a compressed or uncompressed secp256k1 public key.

## Previous Versions

### 1.10.0

- Add transaction memo support: `Kit.send(contract:signer:feeLimit:memo:)` puts the given bytes into `raw_data.data` of a TRX or TRC20 transfer. No transaction is broadcast unless its `raw_data.data` is exactly these bytes, and the returned `txID` is the hash of the broadcast transaction. An error thrown during the broadcast (timeout, cancellation, lost reply) does not prove that the transaction was not sent, so callers must not resend without checking.
- `Kit.estimateFee(contract:memo:)` counts the memo bytes in the bandwidth and returns the memo fee of the network.
- **Source-incompatible:** `Fee` has a new case `memo(amount:)`. An exhaustive `switch` over `Fee` must handle it. The amount is not part of `fee_limit`.
- Add `Kit.SendVerificationError`. A transaction created by the node that carries `data` nobody requested is refused. With a memo, one is also refused for a wrong contract type, a wrong `fee_limit`, unexpected fields (`ref_block_num`, `auths`, `scripts`, the contract's `provider`, `ContractName` or `Permission_id`, unknown fields), a malformed block reference, an expiration more than 1 hour after the device's current time, or any other byte that differs from the transaction the kit builds for the request.
- `Kit.estimateFee(createdTransaction:)` counts a memo the transaction already has, and throws when `raw_data_hex` cannot be decoded.
