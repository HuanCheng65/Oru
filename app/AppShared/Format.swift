import Foundation

/// Text formatting per the copy guidelines: a space between number and
/// unit (a no-break space, so a wrapped sentence keeps "19.6 GB" on one
/// line), upper-case units, " · " between facts.
enum Format {
    /// Decimal units, as Finder shows sizes.
    static func size(_ bytes: UInt64) -> String {
        if bytes < 1000 { return String(localized: "\(bytes) bytes") }
        let units = ["KB", "MB", "GB", "TB"]
        var v = Double(bytes) / 1000
        var i = 0
        while v >= 1000 && i < units.count - 1 {
            v /= 1000
            i += 1
        }
        // KB without decimals; larger units with one, dropping a trailing ".0".
        if i == 0 { return "\(Int(v.rounded()))\u{00A0}KB" }
        let s = String(format: "%.1f", v)
        return (s.hasSuffix(".0") ? String(s.dropLast(2)) : s) + "\u{00A0}" + units[i]
    }

    static func files(_ n: Int) -> String { String(localized: "\(n) files") }

    static func fonts(_ n: Int) -> String { String(localized: "\(n) fonts") }

    static func items(_ n: Int) -> String { String(localized: "\(n) items") }

    static func joined(_ parts: String...) -> String { parts.joined(separator: " · ") }

    /// File names inside UI text are wrapped in the language's quotes.
    static func quoted(_ name: String) -> String {
        String(localized: "“\(name)”", comment: "A file name quoted in a sentence")
    }
}
