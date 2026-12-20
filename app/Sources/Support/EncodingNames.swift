import Foundation

extension EncodingChoice {
    /// The name shown in the encoding menu. The engine names its choices in
    /// Chinese for the command line; the app translates them by id.
    var localizedLabel: String {
        switch id {
        case "gbk": String(localized: "简体中文（GBK）")
        case "big5": String(localized: "繁体中文（Big5）")
        case "shift_jis": String(localized: "日文（Shift_JIS）")
        case "euc-kr": String(localized: "韩文（EUC-KR）")
        case "cp437": String(localized: "西文（DOS）")
        case "windows-1252": String(localized: "西文（Windows）")
        case "cp866": String(localized: "西里尔文（DOS）")
        case "windows-1251": String(localized: "西里尔文（Windows）")
        case "utf-8": String(localized: "Unicode（UTF-8）")
        default: preconditionFailure("the engine offers encoding \(id), which the app does not name")
        }
    }
}
