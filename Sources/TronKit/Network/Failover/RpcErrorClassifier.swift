import Alamofire
import Foundation
import HsToolKit

enum RpcErrorClassifier {
    private static let rateLimitPhrases = [
        "rate limit",
        "too many requests",
        "limit exceeded",
        "quota",
        "capacity exceeded",
        "request count exceeded",
        // TronGrid's wording for an API key over its quota, returned with status 403
        "frequency limit",
    ]

    private static let nodeFaultPhrases = [
        "header not found",
        "missing trie node",
        "no state available",
        "upstream",
        "service unavailable",
        "timeout",
        "timed out",
    ]

    /// Replies another node would give the same way; the JSON-RPC errors that are thrown at once, without asking another node.
    private static let requestErrorPhrases = [
        "insufficient funds",
        "nonce too low",
        "intrinsic gas",
        "query returned more",
    ]

    private static let requestErrorCodes: Set<Int> = [
        -32602, // invalid params
        -32600, // invalid request
        -32700, // parse error
    ]

    /// Full-node reply codes stating that the node did not take the request.
    private static let notDeliveredFullNodeCodes: Set<String> = [
        "SERVER_BUSY",
        "NO_CONNECTION",
        "NOT_ENOUGH_EFFECTIVE_CONNECTION",
        "BLOCK_UNSOLIDIFIED",
    ]

    /// Full-node reply codes another node may not give: the transaction refers to a block this node does not know.
    private static let unsupportedFullNodeCodes: Set<String> = [
        "TAPOS_ERROR",
    ]

    private static let deviceOfflineCodes: Set<URLError.Code> = [
        .notConnectedToInternet,
        .dataNotAllowed,
        .internationalRoamingOff,
    ]

    private static let notDeliveredCodes: Set<URLError.Code> = [
        .cannotFindHost,
        .cannotConnectToHost,
        .dnsLookupFailed,
        .secureConnectionFailed,
        .serverCertificateHasBadDate,
        .serverCertificateUntrusted,
        .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid,
        .clientCertificateRejected,
        .clientCertificateRequired,
        .appTransportSecurityRequiresSecureConnection,
    ]

    /// `isSafeToResend` is the request's `NodeRequest.isSafeToResend`: for a re-sendable request an unrecognised JSON-RPC
    /// error is `.unrecognizedError`, which the executor checks against another node before trusting or blaming either.
    static func classify(_ error: Error, isSafeToResend: Bool = true) -> RpcFailureClass {
        if error.isExplicitlyCancelled || error is CancellationError {
            return .cancelled
        }

        if let responseError = error as? NetworkManager.ResponseError {
            return classify(statusCode: responseError.statusCode, json: responseError.json, rawData: responseError.rawData, isSafeToResend: isSafeToResend)
        }

        if let responseError = error as? JsonRpcResponse.ResponseError {
            switch responseError {
            case let .rpcError(rpcError):
                return classify(rpcErrorCode: rpcError.code, message: rpcError.message, isSafeToResend: isSafeToResend)
            case .invalidResult:
                return .requestError
            }
        }

        if let requestError = error as? TronNodeProvider.RequestError {
            switch requestError {
            case .invalidResponse:
                return .nodeFault(.ambiguous)
            case let .fullNodeApiError(code, message):
                return classify(fullNodeErrorCode: code, message: message, isSafeToResend: isSafeToResend)
            case .noNodes:
                return .requestError
            }
        }

        if let urlError = urlError(from: error) {
            return classify(urlError: urlError)
        }

        if error is AFError {
            return .nodeFault(.ambiguous)
        }

        return .requestError
    }

    /// `NetworkManager.ResponseError` has no public initializer, so the HTTP response rows are reachable for tests through this entry point.
    static func classify(statusCode: Int?, json: Any?, rawData: Data? = nil, isSafeToResend: Bool = true) -> RpcFailureClass {
        if let json, case let .error(errorResponse) = JsonRpcResponse.response(jsonObject: json) {
            return classify(rpcErrorCode: errorResponse.error.code, message: errorResponse.error.message, isSafeToResend: isSafeToResend)
        }

        // A request that must not be repeated is only taken as limited on a 4xx status: with a 5xx or no status the node
        // (or a proxy in front of it) may have acted on it whatever the body says.
        let isClientError = statusCode.map { (400 ..< 500).contains($0) } ?? false

        if isRateLimitBody(json: json, rawData: rawData), isSafeToResend || isClientError {
            return .nodeFault(.rateLimited)
        }

        guard let statusCode else {
            return .nodeFault(.ambiguous)
        }

        switch statusCode {
        case 429:
            return .nodeFault(.rateLimited)
        case 408:
            return .nodeFault(.ambiguous)
        case 400 ..< 500:
            // Without a recognisable body a 4xx does not prove the node (or a proxy behind it) did not process the request.
            return isSafeToResend ? .nodeFault(.notDelivered) : .nodeFault(.ambiguous)
        default:
            return .nodeFault(.ambiguous)
        }
    }

    static func classify(rpcErrorCode code: Int, message originalMessage: String, isSafeToResend: Bool = true) -> RpcFailureClass {
        let message = originalMessage.lowercased()

        if code == 429 || containsRateLimitPhrase(message) {
            return .nodeFault(.rateLimited)
        }

        if code == -32005, !message.contains("query returned more") {
            return .nodeFault(.rateLimited)
        }

        if code == -32601 {
            return .unsupported
        }

        if code == -32603 || nodeFaultPhrases.contains(where: { message.contains($0) }) {
            return .nodeFault(.ambiguous)
        }

        if isRequestError(code: code, message: message) {
            return .requestError
        }

        // A request that must not be repeated keeps an unrecognised error: it is thrown, not sent to another node.
        return isSafeToResend ? .unrecognizedError(code: code, message: originalMessage) : .requestError
    }

    /// A full-node reply that names an error code (`code` of a java-tron `Return`, or `"Error"` for an `{"Error": ...}` body).
    /// Such a reply comes with HTTP 200, so for a request that must not be repeated a rate-limit message alone is
    /// `.ambiguous`, not `.rateLimited`.
    static func classify(fullNodeErrorCode code: String, message: String, isSafeToResend: Bool = true) -> RpcFailureClass {
        if notDeliveredFullNodeCodes.contains(code) {
            return .nodeFault(.notDelivered)
        }

        if unsupportedFullNodeCodes.contains(code) {
            return .unsupported
        }

        if containsRateLimitPhrase(message.lowercased()) {
            return isSafeToResend ? .nodeFault(.rateLimited) : .nodeFault(.ambiguous)
        }

        return .requestError
    }

    private static func isRequestError(code: Int, message: String) -> Bool {
        if code == 3 || code == -32000, message.contains("execution reverted") {
            return true
        }

        return requestErrorCodes.contains(code) || requestErrorPhrases.contains { message.contains($0) }
    }

    private static func containsRateLimitPhrase(_ lowercasedMessage: String) -> Bool {
        rateLimitPhrases.contains { lowercasedMessage.contains($0) }
    }

    /// TronGrid refuses a key over its quota with `{"Error": "... frequency limit ..."}`; other providers reply with plain text.
    private static func isRateLimitBody(json: Any?, rawData: Data?) -> Bool {
        if let map = json as? [String: Any], let message = map["Error"] as? String, containsRateLimitPhrase(message.lowercased()) {
            return true
        }

        if let rawData, let text = String(data: rawData, encoding: .utf8), containsRateLimitPhrase(text.lowercased()) {
            return true
        }

        return false
    }

    private static func classify(urlError: URLError) -> RpcFailureClass {
        if urlError.code == .cancelled {
            return .cancelled
        }

        if deviceOfflineCodes.contains(urlError.code) {
            return .deviceOffline
        }

        if notDeliveredCodes.contains(urlError.code) {
            return .nodeFault(.notDelivered)
        }

        return .nodeFault(.ambiguous)
    }

    private static func urlError(from error: Error) -> URLError? {
        if let urlError = error as? URLError {
            return urlError
        }

        if let afError = error as? AFError, let urlError = afError.underlyingError as? URLError {
            return urlError
        }

        return nil
    }
}
