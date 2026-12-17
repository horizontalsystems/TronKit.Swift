import Alamofire
import BigInt
import Foundation
import HsExtensions
import HsToolKit

/// Sends the kit's JSON-RPC and full-node requests to the nodes of an `RpcSource`, failing over between them per request.
final class TronNodeProvider {
    /// Longest node error message kept in a `RequestError.fullNodeApiError`.
    static let maxMessageLength = 256

    private let executor: RpcFailoverExecutor
    private let state: State

    convenience init(networkManager: NetworkManager, nodes: [RpcNode]) {
        self.init(nodes: nodes, transport: NetworkTransport(networkManager: networkManager), health: .shared, state: State())
    }

    /// For tests: requests go to `transport`, health is tracked in `health`.
    convenience init(nodes: [RpcNode], transport: INodeTransport, health: RpcNodeHealth) {
        self.init(nodes: nodes, transport: transport, health: health, state: State())
    }

    private init(nodes: [RpcNode], transport: INodeTransport, health: RpcNodeHealth, state: State) {
        self.state = state
        executor = RpcFailoverExecutor(nodes: nodes, transport: transport, health: health)
    }

    private func fullNodeFetch<T>(
        path: String, method: HTTPMethod = .post, parameters: [String: Any], isSafeToResend: Bool = true,
        parse: ([String: Any]) throws -> T
    ) async throws -> T {
        let request = await NodeRequest(
            style: .fullNode, path: path, method: method, parameters: parameters, isSafeToResend: isSafeToResend,
            apiKeyOffset: state.nextApiKeyOffset()
        )

        return try await executor.execute(request: request) { json in
            try parse(Self.fullNodeMap(json))
        }
    }

    /// The reply as a dictionary; java-tron's `{"Error": "..."}` reply (HTTP 200) becomes a full-node error.
    private static func fullNodeMap(_ json: Any) throws -> [String: Any] {
        guard let map = json as? [String: Any] else {
            throw RequestError.invalidResponse
        }

        if let error = map["Error"] as? String {
            throw RequestError.fullNodeApiError(code: "Error", message: sanitizedMessage(error))
        }

        return map
    }

    /// The `result` object of `triggersmartcontract` / `estimateenergy`: `{"result": true}` on success, `code` and `message`
    /// on failure (`result: false` may be omitted, being the proto3 default).
    private static func checkResult(map: [String: Any]) throws {
        guard let resultMap = map["result"] as? [String: Any] else {
            throw RequestError.invalidResponse
        }

        let result = resultMap["result"] as? Bool

        if result == true {
            return
        }

        guard result == false || resultMap["code"] is String else {
            throw RequestError.invalidResponse
        }

        throw RequestError.fullNodeApiError(
            code: (resultMap["code"] as? String) ?? "Unknown",
            message: decodedMessage(resultMap["message"])
        )
    }

    /// The reply of `broadcasttransaction` / `broadcasthex`. Every java-tron rejection comes with HTTP 200, so only a
    /// positive failure signal throws: an unusual but successful proxy reply keeps working.
    static func checkBroadcastReply(_ json: Any) throws {
        guard let map = json as? [String: Any] else {
            return
        }

        if let error = map["Error"] as? String {
            throw RequestError.fullNodeApiError(code: "Error", message: sanitizedMessage(error))
        }

        let result = map["result"] as? Bool
        let code = map["code"] as? String

        if result == true {
            return
        }

        switch code {
        case "SUCCESS":
            return
        // This exact signed transaction is already known to the node
        case "DUP_TRANSACTION_ERROR":
            return
        case nil where result != false:
            return
        default:
            throw RequestError.fullNodeApiError(code: code ?? "Unknown", message: decodedMessage(map["message"]))
        }
    }

    /// java-tron hex-encodes the message of a `Return`; a message that is not hex of UTF-8 text is kept as it is. The
    /// result is sanitized (see `sanitizedMessage`).
    static func decodedMessage(_ value: Any?) -> String {
        guard let message = value as? String else {
            return ""
        }

        guard !message.isEmpty, message.count % 2 == 0,
              message.range(of: "^[0-9a-fA-F]+$", options: .regularExpression) != nil,
              let data = message.hs.hexData,
              let text = String(data: data, encoding: .utf8)
        else {
            return sanitizedMessage(message)
        }

        return sanitizedMessage(text)
    }

    /// A node's error text made safe to show: control characters and Unicode format characters (bidi overrides and
    /// isolates, zero-width characters) dropped, then cut to `maxMessageLength` characters.
    static func sanitizedMessage(_ message: String) -> String {
        let scalars = message.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format: return false
            default: return true
            }
        }

        return String(String.UnicodeScalarView(scalars).prefix(maxMessageLength))
    }
}

// MARK: - IRpcApiProvider

extension TronNodeProvider: IRpcApiProvider {
    func fetch<T>(rpc: JsonRpc<T>) async throws -> T {
        let id = await state.nextRpcId()
        let request = await NodeRequest(
            style: .jsonRpc, path: "jsonrpc", method: .post, parameters: rpc.parameters(id: id), isSafeToResend: true,
            apiKeyOffset: state.nextApiKeyOffset()
        )

        return try await executor.execute(request: request) { json in
            guard let rpcResponse = JsonRpcResponse.response(jsonObject: json) else {
                throw RequestError.invalidResponse
            }

            return try rpc.parse(response: rpcResponse)
        }
    }
}

// MARK: - INodeApiProvider

extension TronNodeProvider: INodeApiProvider {
    func fetchAccount(address: String) async throws -> NodeAccountResponse? {
        try await fullNodeFetch(path: "wallet/getaccount", parameters: ["address": address, "visible": true]) { map -> NodeAccountResponse? in
            // Only an empty object means that the account does not exist / is inactive. An active account with 0 TRX comes
            // without `balance`.
            guard !map.isEmpty else {
                return nil
            }

            // A reply without both fields, like an error message, is not an account
            guard map["address"] != nil || map["balance"] != nil, let balance = (map["balance"] ?? 0) as? Int, balance >= 0 else {
                throw RequestError.invalidResponse
            }

            return NodeAccountResponse(balance: BigUInt(balance))
        }
    }

    func fetchChainParameters() async throws -> [ChainParameterResponse] {
        try await fullNodeFetch(path: "wallet/getchainparameters", method: .get, parameters: [:]) { map in
            guard let chainParameter = map["chainParameter"] as? [[String: Any]] else {
                throw RequestError.invalidResponse
            }

            return try chainParameter.map { try ChainParameterResponse(JSON: $0) }
        }
    }

    func createTransaction(ownerAddress: String, toAddress: String, amount: Int) async throws -> CreatedTransactionResponse {
        // Only builds an unsigned transaction, so it is safe to ask another node
        try await fullNodeFetch(
            path: "wallet/createtransaction",
            parameters: ["owner_address": ownerAddress, "to_address": toAddress, "amount": amount]
        ) { map in
            try CreatedTransactionResponse(JSON: map)
        }
    }

    func triggerSmartContract(
        ownerAddress: String, contractAddress: String, functionSelector: String, parameter: String,
        callValue: Int? = nil, callTokenValue: Int? = nil, tokenId: Int? = nil,
        feeLimit: Int
    ) async throws -> CreatedTransactionResponse {
        var parameters: Parameters = [
            "owner_address": ownerAddress,
            "contract_address": contractAddress,
            "function_selector": functionSelector,
            "parameter": parameter,
            "fee_limit": feeLimit,
        ]

        callValue.flatMap { parameters["call_value"] = $0 }
        callTokenValue.flatMap { parameters["call_token_value"] = $0 }
        tokenId.flatMap { parameters["token_id"] = $0 }

        // Only builds an unsigned transaction, so it is safe to ask another node
        return try await fullNodeFetch(path: "wallet/triggersmartcontract", parameters: parameters) { map in
            try Self.checkResult(map: map)

            guard let transactionMap = map["transaction"] as? [String: Any] else {
                throw RequestError.invalidResponse
            }

            return try CreatedTransactionResponse(JSON: transactionMap)
        }
    }

    func broadcastTransaction(hexData: Data) async throws {
        // The node may have taken the transaction although its reply was lost
        let request = await NodeRequest(
            style: .fullNode, path: "wallet/broadcasthex", method: .post,
            parameters: ["transaction": hexData.hs.hex], isSafeToResend: false,
            apiKeyOffset: state.nextApiKeyOffset()
        )

        try await executor.execute(request: request) { json in
            try Self.checkBroadcastReply(json)
        }
    }

    func broadcastTransaction(createdTransaction: CreatedTransactionResponse, signature: Data) async throws {
        // The node may have taken the transaction although its reply was lost
        let request = await NodeRequest(
            style: .fullNode, path: "wallet/broadcasttransaction", method: .post,
            parameters: [
                "visible": createdTransaction.visible ?? false,
                "txID": createdTransaction.txID.hs.hex,
                "raw_data": createdTransaction.rawDataMap,
                "raw_data_hex": createdTransaction.rawDataHex.hs.hex,
                "signature": [signature.hs.hexString],
            ],
            isSafeToResend: false,
            apiKeyOffset: state.nextApiKeyOffset()
        )

        try await executor.execute(request: request) { json in
            try Self.checkBroadcastReply(json)
        }
    }

    func estimateEnergy(ownerAddress: String, contractAddress: String, functionSelector: String, parameter: String) async throws -> Int {
        try await fullNodeFetch(
            path: "wallet/estimateenergy",
            parameters: [
                "owner_address": ownerAddress,
                "contract_address": contractAddress,
                "function_selector": functionSelector,
                "parameter": parameter,
            ]
        ) { map in
            try Self.checkResult(map: map)

            guard let energyRequired = map["energy_required"] as? Int else {
                throw RequestError.invalidResponse
            }

            return energyRequired
        }
    }
}

extension TronNodeProvider {
    /// Errors of a node's reply, and of a provider without nodes.
    enum RequestError: Error {
        case invalidResponse
        case fullNodeApiError(code: String, message: String)
        case noNodes
    }

    /// The API key for try `attempt` of a request with `offset` on `node`, skipping empty keys; nil when it has none.
    static func apiKey(node: RpcNode, offset: Int, attempt: Int) -> String? {
        let apiKeys = node.apiKeys.filter { !$0.isEmpty }

        guard !apiKeys.isEmpty else {
            return nil
        }

        return apiKeys[(offset % apiKeys.count + attempt % apiKeys.count) % apiKeys.count]
    }

    /// The provider's per-request mutable state.
    private actor State {
        private var currentRpcId = 0
        private var currentApiKeyOffset = 0

        func nextRpcId() -> Int {
            currentRpcId += 1
            return currentRpcId
        }

        /// A new start offset in the nodes' API keys for each request, so that requests take the keys in turn.
        func nextApiKeyOffset() -> Int {
            let offset = currentApiKeyOffset
            currentApiKeyOffset = currentApiKeyOffset == Int.max ? 0 : currentApiKeyOffset + 1
            return offset
        }
    }

    private struct NetworkTransport: INodeTransport {
        let networkManager: NetworkManager

        func send(node: RpcNode, request: NodeRequest, attempt: Int, timeout: TimeInterval?) async throws -> Any {
            var headers = HTTPHeaders()

            if let auth = node.auth {
                let base64 = Data(auth.utf8).base64EncodedString()
                headers.add(.init(name: "Authorization", value: "Basic \(base64)"))
            }

            for (name, value) in node.headers {
                headers.add(.init(name: name, value: value))
            }

            if let apiKey = TronNodeProvider.apiKey(node: node, offset: request.apiKeyOffset, attempt: attempt) {
                headers.add(.init(name: "TRON-PRO-API-KEY", value: apiKey))
            }

            let baseUrl = node.url.absoluteString
            let url = (baseUrl.hasSuffix("/") ? baseUrl : baseUrl + "/") + request.path
            let encoding: ParameterEncoding = request.method == .get ? URLEncoding.default : JSONEncoding.default

            return try await networkManager.fetchJson(
                url: url,
                method: request.method,
                parameters: request.parameters,
                encoding: encoding,
                headers: headers,
                interceptor: nil,
                responseCacherBehavior: .doNotCache,
                timeout: timeout
            )
        }
    }
}
