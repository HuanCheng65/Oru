import Foundation

extension EncodingChoice {
    /// The name shown in the encoding menu. The engine names its choices in
    /// Chinese for the command line; the app translates them by id.
    var localizedLabel: String {
        switch id {
        case "gbk": String(localized: "Chinese, Simplified (GBK)")
        case "big5": String(localized: "Chinese, Traditional (Big5)")
        case "shift_jis": String(localized: "Japanese (Shift_JIS)")
        case "euc-kr": String(localized: "Korean (EUC-KR)")
        case "cp437": String(localized: "Western (DOS)")
        case "windows-1252": String(localized: "Western (Windows)")
        case "cp866": String(localized: "Cyrillic (DOS)")
        case "windows-1251": String(localized: "Cyrillic (Windows)")
        case "utf-8": String(localized: "Unicode (UTF-8)")
        default: preconditionFailure("the engine offers encoding \(id), which the app does not name")
        }
    }
}
