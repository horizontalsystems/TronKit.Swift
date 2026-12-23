# Change Log

All notable changes to this project will be documented in this file.

## Current Version

### 1.10.0

- Add transaction memo support: `Kit.send(contract:signer:feeLimit:memo:)` puts the given bytes into `raw_data.data` of a TRX or TRC20 transfer. No transaction is broadcast unless its `raw_data.data` is exactly these bytes, and the returned `txID` is the hash of the broadcast transaction. An error thrown during the broadcast (timeout, cancellation, lost reply) does not prove that the transaction was not sent, so callers must not resend without checking.
- `Kit.estimateFee(contract:memo:)` counts the memo bytes in the bandwidth and returns the memo fee of the network.
- **Source-incompatible:** `Fee` has a new case `memo(amount:)`. An exhaustive `switch` over `Fee` must handle it. The amount is not part of `fee_limit`.
- Add `Kit.SendVerificationError`. A transaction created by the node that carries `data` nobody requested is refused. With a memo, one is also refused for a wrong contract type, a wrong `fee_limit`, unexpected fields (`ref_block_num`, `auths`, `scripts`, the contract's `provider`, `ContractName` or `Permission_id`, unknown fields), a malformed block reference, an expiration more than 1 hour after the device's current time, or any other byte that differs from the transaction the kit builds for the request.
- `Kit.estimateFee(createdTransaction:)` counts a memo the transaction already has, and throws when `raw_data_hex` cannot be decoded.
