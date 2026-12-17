import Alamofire
import Foundation
import HsToolKit

class TronGridProvider {
    private let networkManager: NetworkManager
    private let baseUrl: String
    private let syncedState: SyncedState

    private let pageLimit = 200

    init(networkManager: NetworkManager, baseUrl: String, apiKeys: [String]) {
        self.networkManager = networkManager
        self.baseUrl = baseUrl.hasSuffix("/") ? baseUrl : baseUrl + "/"

        syncedState = SyncedState(apiKeys: apiKeys)
    }

    private func currentHeaders() async -> HTTPHeaders {
        var headers = HTTPHeaders()
        if let apiKey = await syncedState.getApiKey() {
            headers.add(.init(name: "TRON-PRO-API-KEY", value: apiKey))
        }
        return headers
    }

    private func extensionApiFetch(path: String, parameters: Parameters) async throws -> (data: [[String: Any]], meta: [String: Any]) {
        let headers = await currentHeaders()
        let json = try await networkManager.fetchJson(url: "\(baseUrl)\(path)", method: .get, parameters: parameters, headers: headers, responseCacherBehavior: .doNotCache)

        guard let map = json as? [String: Any] else {
            throw RequestError.invalidResponse
        }

        guard let status = map["success"] as? Bool, status else {
            throw RequestError.invalidStatus
        }

        guard let data = map["data"] as? [[String: Any]], let meta = map["meta"] as? [String: Any] else {
            throw RequestError.invalidResponse
        }

        return (data, meta)
    }
}

extension TronGridProvider {
    var source: String {
        baseUrl
    }
}

// MARK: - IHistoryProvider

extension TronGridProvider: IHistoryProvider {
    func fetchAccountInfo(address: String) async throws -> AccountInfoResponse {
        let result = try await extensionApiFetch(path: "v1/accounts/\(address)", parameters: [:])

        guard !result.data.isEmpty else {
            throw RequestError.failedToFetchAccountInfo
        }

        return try AccountInfoResponse(JSON: result.data[0])
    }

    func fetchTransactions(address: String, minTimestamp: Int, cursor: String?) async throws -> ([ITransactionResponse], nextCursor: String?) {
        let path = "v1/accounts/\(address)/transactions"
        var parameters: Parameters = [
            "only_confirmed": true,
            "order_by": "block_timestamp,asc",
            "limit": pageLimit,
            "min_timestamp": minTimestamp,
        ]

        cursor.flatMap { parameters["fingerprint"] = $0 }

        let result = try await extensionApiFetch(path: path, parameters: parameters)
        let transactions = result.data.compactMap { json -> ITransactionResponse? in
            if json["internal_tx_id"] is String {
                return try? InternalTransactionResponse(JSON: json)
            } else {
                return try? TransactionResponse(JSON: json)
            }
        }

        // By the received count: an unparseable item must not end the paging
        let nextCursor: String? = result.data.count < pageLimit ? nil : (result.meta["fingerprint"] as? String)
        return (transactions, nextCursor)
    }

    func fetchTrc20Transactions(address: String, minTimestamp: Int, cursor: String?) async throws -> ([Trc20TransactionResponse], nextCursor: String?) {
        let path = "v1/accounts/\(address)/transactions/trc20"
        var parameters: Parameters = [
            "only_confirmed": true,
            "order_by": "block_timestamp,asc",
            "limit": pageLimit,
            "min_timestamp": minTimestamp,
        ]

        cursor.flatMap { parameters["fingerprint"] = $0 }

        let result = try await extensionApiFetch(path: path, parameters: parameters)
        let transactions = result.data.compactMap { try? Trc20TransactionResponse(JSON: $0) }
        // By the received count: an unparseable item must not end the paging
        let nextCursor: String? = result.data.count < pageLimit ? nil : (result.meta["fingerprint"] as? String)
        return (transactions, nextCursor)
    }
}

extension TronGridProvider {
    enum RequestError: Error {
        case invalidResponse
        case invalidStatus
        case failedToFetchAccountInfo
    }

    actor SyncedState {
        private let apiKeys: [String]
        private var index = 0

        init(apiKeys: [String]) {
            self.apiKeys = apiKeys
        }

        func getApiKey() -> String? {
            guard !apiKeys.isEmpty else { return nil }
            index = (index + 1) % apiKeys.count
            return apiKeys[index]
        }
    }
}
