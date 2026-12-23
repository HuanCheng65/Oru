import Foundation

/// Tells a web page that is whole by itself from one that shows properly
/// only with the files around it.
enum WebPage {
    /// Whether the page at `url`, a copy of `node`, may use other files of
    /// `tree`. What a script loads cannot be told from the page, so one with
    /// a script may.
    static func needsOthers(_ url: URL, node: Node, in tree: Tree) throws -> Bool {
        guard tree.fileCount > 1 else { return false }
        var text: NSString?
        let encoding = NSString.stringEncoding(for: try Data(contentsOf: url), convertedString: &text, usedLossyConversion: nil)
        // Not readable as text: nothing says it stands alone.
        guard encoding != 0, let page = text as String? else { return true }
        if page.range(of: "<script", options: .caseInsensitive) != nil { return true }

        // Every stretch of the page that names a file of the archive counts,
        // wherever it stands. macOS and Windows tell no case apart.
        let files = Set(tree.byPath.values.filter { !$0.isDir && $0.path != node.path }.map { $0.path.lowercased() })
        let quotes = CharacterSet(charactersIn: "\"'")
        let ends = quotes.union(.whitespacesAndNewlines).union(CharacterSet(charactersIn: "()<>=,;"))
        // Names with spaces stand in quotes.
        return [quotes, ends].contains { separators in
            page.components(separatedBy: separators).contains { piece in
                path(piece, from: node.parent).map { files.contains($0.lowercased()) } ?? false
            }
        }
    }

    /// The place in the archive that `reference`, on a page in `folder`,
    /// leads to; nil for one that leads nowhere in it.
    private static func path(_ reference: String, from folder: String) -> String? {
        let plain = reference.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "\\", with: "/")
        let name = plain.prefix { $0 != "?" && $0 != "#" }
        guard !name.isEmpty, !name.hasPrefix("/"), let decoded = String(name).removingPercentEncoding else { return nil }
        var parts = folder.split(separator: "/").map(String.init)
        for part in decoded.split(separator: "/") where part != "." {
            if part != ".." {
                parts.append(String(part))
            } else if parts.popLast() == nil {
                return nil
            }
        }
        return parts.joined(separator: "/")
    }
}
