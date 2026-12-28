# TronKit.Swift

`TronKit.Swift` is a native(Swift) toolkit for TRON network. It's implemented and used by [Unstoppable Wallet](https://github.com/horizontalsystems/unstoppable-wallet-ios), a multi-currency crypto wallet.

## Core Features

- [x] Local storage of account data (TRX, TRC-10, TRC-20 balances and transactions)
- [x] Synchronization over **HTTP/WebSocket**
- [x] **Watch accounts**. Restore with any address
- [x] Can be extended to natively support any smart contract


## Usage

### Initialization

First you need to initialize an `TronKit.Kit` instance

```swift
import TronKit

let address = try Address(address: "T...")

let tronKit = try Kit.instance(
        address: address,
        network: .mainNet,
        walletId: "unique_wallet_id",
        rpcSource: .tronGrid(network: .mainNet, apiKeys: ["<TronGrid API key>"]),
        transactionSource: .tronGrid(network: .mainNet, apiKeys: ["<TronGrid API key>"]),
        minLogLevel: .error
)
```

### RPC source

The `rpcSource` gives the nodes the kit sends its JSON-RPC (`/jsonrpc`) and full-node (`/wallet/*`) requests to; each node must serve both at its base URL.

```swift
// A single node
let single = RpcSource(urls: [URL(string: "https://my-node.example")!], auth: "user:password")

// TronGrid with API keys, rotated per request
let tronGrid = RpcSource.tronGrid(network: .mainNet, apiKeys: ["key1", "key2"])

// A pool of nodes, each with its own credentials
let pool = RpcSource(nodes: [
    RpcNode(url: URL(string: "https://node1.example")!, headers: ["X-API-Key": "..."]),
    .tronGrid(network: .mainNet, apiKeys: ["key1"]),
    RpcNode(url: URL(string: "https://my-node.example")!, auth: "user:password", isUserAdded: true),
])
```

`RpcSource(urls:apiKeys:auth:headers:)` pools all the given URLs but gives the API keys, auth and headers to the node of the first URL only; the other URLs are used without credentials, so a secret meant for one backend is never sent to another. To give credentials to more than one node, use `RpcSource(nodes:)` with an `RpcNode` per node.

With several nodes each request goes to the first healthy node in the given order and, when that node is unreachable, returns a server error or is rate limited, the same request goes to the next node; a failed node is moved behind the others for a cool-down that starts at 30 seconds (60 for a rate limit) and doubles up to 10 minutes. Errors in the request itself (a reverted call, a rejected transaction) are thrown at once, and a broadcast is never sent to another node after a failure that leaves open whether the first node took it. A single node is tried up to three times on node faults.

### Starting and Stopping

`TronKit.Kit` instance requires to be started with `start` command. This start the process of synchronization with the blockchain state.

```swift
TronKit.start()
TronKit.stop()
```

### Sending with a memo

```swift
let memo = Data("note".utf8)

let fees = try await tronKit.estimateFee(contract: contract, memo: memo)
let transaction = try await tronKit.send(contract: contract, signer: signer, feeLimit: feeLimit, memo: memo)
```

No transaction is broadcast unless its `raw_data.data` is exactly these bytes; `transaction.txID` is the hash of the broadcast transaction. An empty memo is an error, `nil` sends without a memo.

An error thrown during the broadcast (timeout, cancellation, lost reply) does not prove that the transaction was not sent, so do not resend without checking.

With a memo the estimate includes `.memo(amount:)`, the fee the network charges for it. It is not a resource cost, so do not count it in `feeLimit`.

### Signing

The kit never needs the private key. `Kit.send` takes any `ISigner`: the kit builds and hashes the transaction and hands over only the 32-byte hash.

```swift
struct MySigner: ISigner {
    let publicKey: Data // compressed (33 bytes) or uncompressed (65 bytes)

    func sign(digest: Data) async throws -> Data {
        // read the key from where it is kept, sign, wipe it; return r (32) + s (32) + recovery id (0 or 1)
    }
}

let address = try Signer.address(publicKey: signer.publicKey)
let transaction = try await tronKit.send(contract: contract, signer: signer, feeLimit: feeLimit)
```

Nothing is broadcast when the signer throws (its error is thrown as it is) or returns anything but a 65-byte signature of that hash by its public key (`Kit.SignError`).

## Installation

### Swift Package Manager

[Swift Package Manager](https://www.swift.org/package-manager) is a dependency manager for Swift projects. You can install it with the following command:

```swift
dependencies: [
    .package(url: "https://github.com/horizontalsystems/TronKit.Swift.git", .upToNextMajor(from: "1.0.0"))
]
```

## Prerequisites

* Xcode 10.0+
* Swift 5.5+
* iOS 13+


## Example Project

All features of the library are used in example project located in `iOS Example` folder. It can be referred as a starting point for usage of the library.

## License

The `TronKit.Swift` toolkit is open source and available under the terms of the [MIT License](https://github.com/horizontalsystems/TronKit.Swift/blob/master/LICENSE).

