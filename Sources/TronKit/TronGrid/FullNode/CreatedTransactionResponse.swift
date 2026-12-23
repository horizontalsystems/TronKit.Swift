import Foundation
import HsExtensions
import ObjectMapper

public struct CreatedTransactionResponse: ImmutableMappable {
    let rawData: TransactionResponse.RawData
    public let visible: Bool?
    public let txID: Data
    public let rawDataMap: [String: Any]
    public let rawDataHex: Data

    public init(map: Map) throws {
        visible = (try? map.value("visible")) ?? false
        txID = try map.value("txID", using: HexDataTransform())
        rawData = try map.value("raw_data")
        rawDataMap = try map.value("raw_data")
        rawDataHex = try map.value("raw_data_hex", using: HexDataTransform())
    }

    init(visible: Bool?, txID: Data, rawData: TransactionResponse.RawData, rawDataMap: [String: Any], rawDataHex: Data) {
        self.visible = visible
        self.txID = txID
        self.rawData = rawData
        self.rawDataMap = rawDataMap
        self.rawDataHex = rawDataHex
    }

    /// The same transaction after `memo` was put into its raw data, which gives it new bytes and a new hash
    func withMemo(_ memo: Data, txID: Data, rawDataHex: Data) -> CreatedTransactionResponse {
        var rawDataMap = rawDataMap
        rawDataMap["data"] = memo.hs.hex

        return CreatedTransactionResponse(visible: visible, txID: txID, rawData: rawData, rawDataMap: rawDataMap, rawDataHex: rawDataHex)
    }
}
