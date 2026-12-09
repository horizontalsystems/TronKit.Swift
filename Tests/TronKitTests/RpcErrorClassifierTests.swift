import Alamofire
import Foundation
import HsToolKit
@testable import TronKit
import XCTest

final class RpcErrorClassifierTests: XCTestCase {
    // MARK: Cancellation and connectivity

    func testTaskErrorIsCancelled() {
        XCTAssertEqual(RpcErrorClassifier.classify(NetworkManager.TaskError()), .cancelled)
    }

    func testCancellationErrorIsCancelled() {
        XCTAssertEqual(RpcErrorClassifier.classify(CancellationError()), .cancelled)
    }

    func testExplicitlyCancelledAFErrorIsCancelled() {
        XCTAssertEqual(RpcErrorClassifier.classify(AFError.explicitlyCancelled), .cancelled)
    }

    func testCancelledUrlErrorIsCancelled() {
        XCTAssertEqual(RpcErrorClassifier.classify(AFError.sessionTaskFailed(error: URLError(.cancelled))), .cancelled)
    }

    func testNotConnectedToInternetIsDeviceOffline() {
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.notConnectedToInternet)), .deviceOffline)
        XCTAssertEqual(RpcErrorClassifier.classify(AFError.sessionTaskFailed(error: URLError(.notConnectedToInternet))), .deviceOffline)
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.dataNotAllowed)), .deviceOffline)
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.internationalRoamingOff)), .deviceOffline)
    }

    func testUnreachableHostIsNotDelivered() {
        XCTAssertEqual(RpcErrorClassifier.classify(AFError.sessionTaskFailed(error: URLError(.cannotFindHost))), .nodeFault(.notDelivered))
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.cannotConnectToHost)), .nodeFault(.notDelivered))
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.dnsLookupFailed)), .nodeFault(.notDelivered))
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.secureConnectionFailed)), .nodeFault(.notDelivered))
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.serverCertificateUntrusted)), .nodeFault(.notDelivered))
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.clientCertificateRequired)), .nodeFault(.notDelivered))
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.appTransportSecurityRequiresSecureConnection)), .nodeFault(.notDelivered))
    }

    func testTimeoutInsideSessionTaskFailedIsAmbiguous() {
        XCTAssertEqual(RpcErrorClassifier.classify(AFError.sessionTaskFailed(error: URLError(.timedOut))), .nodeFault(.ambiguous))
    }

    func testOtherUrlErrorsAreAmbiguous() {
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.networkConnectionLost)), .nodeFault(.ambiguous))
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.badServerResponse)), .nodeFault(.ambiguous))
        XCTAssertEqual(RpcErrorClassifier.classify(URLError(.unknown)), .nodeFault(.ambiguous))
    }

    func testOtherAFErrorIsAmbiguous() {
        XCTAssertEqual(RpcErrorClassifier.classify(AFError.sessionDeinitialized), .nodeFault(.ambiguous))
    }

    // MARK: HTTP responses

    func testStatus429IsRateLimited() {
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 429, json: nil), .nodeFault(.rateLimited))
    }

    func testStatus5xxIsAmbiguous() {
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 503, json: nil), .nodeFault(.ambiguous))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 500, json: ["message": "internal"]), .nodeFault(.ambiguous))
    }

    func testStatus408IsAmbiguous() {
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 408, json: nil), .nodeFault(.ambiguous))
    }

    func testClientErrorStatusesAreNotDelivered() {
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 403, json: nil), .nodeFault(.notDelivered))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 401, json: nil), .nodeFault(.notDelivered))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 404, json: nil), .nodeFault(.notDelivered))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 405, json: nil), .nodeFault(.notDelivered))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 400, json: nil), .nodeFault(.notDelivered))
    }

    func testClientErrorStatusesAreAmbiguousWhenNotSafeToResend() {
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 403, json: nil, isSafeToResend: false), .nodeFault(.ambiguous))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 400, json: nil, isSafeToResend: false), .nodeFault(.ambiguous))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 429, json: nil, isSafeToResend: false), .nodeFault(.rateLimited))
    }

    func testSuccessStatusWithoutJsonIsAmbiguous() {
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 200, json: nil), .nodeFault(.ambiguous))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: nil, json: nil), .nodeFault(.ambiguous))
    }

    func testStatus400WithExecutionRevertedBodyIsRequestError() {
        let json = errorResponseJson(code: -32000, message: "execution reverted")
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 400, json: json), .requestError)
    }

    func testStatus200WithRateLimitBodyIsRateLimited() {
        let json = errorResponseJson(code: -32000, message: "Too Many Requests")
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 200, json: json), .nodeFault(.rateLimited))
    }

    func testTronGridFrequencyLimitIsRateLimited() {
        let message = "The key exceeds the frequency limit(15), and the query server is suspended for 30s"
        let json: [String: Any] = ["Success": false, "Error": message]
        let rawData = try? JSONSerialization.data(withJSONObject: json)

        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 403, json: json), .nodeFault(.rateLimited))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 403, json: nil, rawData: rawData), .nodeFault(.rateLimited))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 403, json: json, isSafeToResend: false), .nodeFault(.rateLimited))
    }

    func testPlainTextRateLimitBodyIsRateLimited() {
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 403, json: nil, rawData: Data("Rate limit exceeded".utf8)), .nodeFault(.rateLimited))
    }

    func testRateLimitBodyWith5xxOrNoStatusIsRateLimitedWhenSafeToResend() {
        let rawData = Data("Rate limit exceeded".utf8)

        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 503, json: nil, rawData: rawData), .nodeFault(.rateLimited))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: nil, json: nil, rawData: rawData), .nodeFault(.rateLimited))
    }

    func testRateLimitBodyIsRateLimitedOn4xxWhenNotSafeToResend() {
        let rawData = Data("Too many requests".utf8)
        let json: [String: Any] = ["Error": "The key exceeds the frequency limit(15)"]

        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 429, json: nil, rawData: rawData, isSafeToResend: false), .nodeFault(.rateLimited))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 403, json: json, isSafeToResend: false), .nodeFault(.rateLimited))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 418, json: nil, rawData: rawData, isSafeToResend: false), .nodeFault(.rateLimited))
    }

    func testRateLimitBodyWith5xxOrNoStatusIsAmbiguousWhenNotSafeToResend() {
        let rawData = Data("Rate limit exceeded".utf8)
        let json: [String: Any] = ["Error": "The key exceeds the frequency limit(15)"]

        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 500, json: nil, rawData: rawData, isSafeToResend: false), .nodeFault(.ambiguous))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 503, json: json, isSafeToResend: false), .nodeFault(.ambiguous))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: nil, json: json, rawData: rawData, isSafeToResend: false), .nodeFault(.ambiguous))
    }

    // MARK: JSON-RPC errors

    func testRateLimitCodesAndMessages() {
        XCTAssertEqual(classify(code: 429, message: "slow down"), .nodeFault(.rateLimited))
        XCTAssertEqual(classify(code: -32005, message: "rate exceeded"), .nodeFault(.rateLimited))
        XCTAssertEqual(classify(code: -32000, message: "Rate limit reached"), .nodeFault(.rateLimited))
        XCTAssertEqual(classify(code: -32000, message: "daily request count exceeded"), .nodeFault(.rateLimited))
        XCTAssertEqual(classify(code: -32001, message: "Quota used up"), .nodeFault(.rateLimited))
        XCTAssertEqual(classify(code: -32000, message: "capacity exceeded"), .nodeFault(.rateLimited))
        XCTAssertEqual(classify(code: -32000, message: "exceeds the frequency limit"), .nodeFault(.rateLimited))
    }

    func testQueryReturnedMoreIsRequestError() {
        XCTAssertEqual(classify(code: -32005, message: "query returned more than 10000 results"), .requestError)
    }

    func testExecutionRevertedIsRequestError() {
        XCTAssertEqual(classify(code: 3, message: "execution reverted"), .requestError)
        XCTAssertEqual(classify(code: -32000, message: "execution reverted"), .requestError)
    }

    func testOtherLegitimateErrorsAreRequestErrors() {
        XCTAssertEqual(classify(code: -32000, message: "insufficient funds for gas * price + value"), .requestError)
        XCTAssertEqual(classify(code: -32602, message: "invalid params"), .requestError)
        XCTAssertEqual(classify(code: -32600, message: "invalid request"), .requestError)
        XCTAssertEqual(classify(code: -32700, message: "parse error"), .requestError)
    }

    func testUnrecognisedErrorIsUnrecognizedWhenSafeToResend() {
        XCTAssertEqual(classify(code: -32000, message: "something went wrong"), .unrecognizedError(code: -32000, message: "something went wrong"))
        XCTAssertEqual(classify(code: -32099, message: "Custom provider error"), .unrecognizedError(code: -32099, message: "Custom provider error"))
        XCTAssertEqual(classify(code: 3, message: "custom error"), .unrecognizedError(code: 3, message: "custom error"))
    }

    func testUnrecognisedErrorIsRequestErrorWhenNotSafeToResend() {
        XCTAssertEqual(classify(code: -32000, message: "something went wrong", isSafeToResend: false), .requestError)
        XCTAssertEqual(classify(code: -32000, message: "header not found", isSafeToResend: false), .nodeFault(.ambiguous))
        XCTAssertEqual(classify(code: 429, message: "slow down", isSafeToResend: false), .nodeFault(.rateLimited))
    }

    func testStatus200WithUnrecognisedErrorBodyFollowsSafety() {
        let json = errorResponseJson(code: -32000, message: "something went wrong")
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 200, json: json), .unrecognizedError(code: -32000, message: "something went wrong"))
        XCTAssertEqual(RpcErrorClassifier.classify(statusCode: 200, json: json, isSafeToResend: false), .requestError)
    }

    func testHeaderNotFoundIsAmbiguous() {
        XCTAssertEqual(classify(code: -32000, message: "header not found"), .nodeFault(.ambiguous))
        XCTAssertEqual(classify(code: -32000, message: "upstream error"), .nodeFault(.ambiguous))
        XCTAssertEqual(classify(code: -32000, message: "request timed out"), .nodeFault(.ambiguous))
    }

    func testInternalErrorIsAmbiguous() {
        XCTAssertEqual(classify(code: -32603, message: "internal error"), .nodeFault(.ambiguous))
    }

    func testMethodNotFoundIsUnsupported() {
        XCTAssertEqual(classify(code: -32601, message: "the method eth_feeHistory does not exist/is not available"), .unsupported)
    }

    // MARK: Full-node errors

    func testServerBusyAndNoConnectionAreNotDelivered() {
        XCTAssertEqual(classifyFullNode(code: "SERVER_BUSY"), .nodeFault(.notDelivered))
        XCTAssertEqual(classifyFullNode(code: "NO_CONNECTION"), .nodeFault(.notDelivered))
        XCTAssertEqual(classifyFullNode(code: "NOT_ENOUGH_EFFECTIVE_CONNECTION"), .nodeFault(.notDelivered))
        XCTAssertEqual(classifyFullNode(code: "BLOCK_UNSOLIDIFIED"), .nodeFault(.notDelivered))
    }

    func testTaposErrorIsUnsupported() {
        XCTAssertEqual(classifyFullNode(code: "TAPOS_ERROR", message: "Tapos check error"), .unsupported)
    }

    func testValidationErrorsAreRequestErrors() {
        XCTAssertEqual(classifyFullNode(code: "CONTRACT_VALIDATE_ERROR", message: "Validate TransferContract error, balance is not sufficient."), .requestError)
        XCTAssertEqual(classifyFullNode(code: "SIGERROR", message: "validate signature error"), .requestError)
        XCTAssertEqual(classifyFullNode(code: "Error", message: "class org.tron.core.exception.ContractValidateException : balance is not sufficient"), .requestError)
        XCTAssertEqual(classifyFullNode(code: "TRANSACTION_EXPIRATION_ERROR", message: "Transaction expired"), .requestError)
    }

    func testFullNodeRateLimitMessageIsRateLimited() {
        XCTAssertEqual(classifyFullNode(code: "Error", message: "The key exceeds the frequency limit(15)"), .nodeFault(.rateLimited))
    }

    func testFullNodeRateLimitMessageIsAmbiguousWhenNotSafeToResend() {
        XCTAssertEqual(
            classifyFullNode(code: "Error", message: "The key exceeds the frequency limit(15)", isSafeToResend: false),
            .nodeFault(.ambiguous)
        )
    }

    // MARK: Other errors

    func testInvalidResponseIsAmbiguous() {
        XCTAssertEqual(RpcErrorClassifier.classify(TronNodeProvider.RequestError.invalidResponse), .nodeFault(.ambiguous))
    }

    func testNoNodesIsRequestError() {
        XCTAssertEqual(RpcErrorClassifier.classify(TronNodeProvider.RequestError.noNodes), .requestError)
    }

    func testInvalidResultIsRequestError() {
        XCTAssertEqual(RpcErrorClassifier.classify(JsonRpcResponse.ResponseError.invalidResult(value: nil)), .requestError)
    }

    func testUnknownErrorIsRequestError() {
        XCTAssertEqual(RpcErrorClassifier.classify(UnknownError()), .requestError)
    }

    // MARK: Helpers

    private struct UnknownError: Error {}

    private func classify(code: Int, message: String, isSafeToResend: Bool = true) -> RpcFailureClass {
        RpcErrorClassifier.classify(rpcError(code: code, message: message), isSafeToResend: isSafeToResend)
    }

    private func classifyFullNode(code: String, message: String = "", isSafeToResend: Bool = true) -> RpcFailureClass {
        RpcErrorClassifier.classify(TronNodeProvider.RequestError.fullNodeApiError(code: code, message: message), isSafeToResend: isSafeToResend)
    }

    private func rpcError(code: Int, message: String) -> Error {
        guard case let .error(response) = JsonRpcResponse.response(jsonObject: errorResponseJson(code: code, message: message)) else {
            XCTFail("Invalid fixture")
            return UnknownError()
        }

        return JsonRpcResponse.ResponseError.rpcError(response.error)
    }

    private func errorResponseJson(code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": 1, "error": ["code": code, "message": message]]
    }
}
