import Foundation

/// A command from Finder's right-click menu, handed to the app as a
/// oru: URL: the sandboxed Finder extension can open a URL without
/// any other channel to the app. The Services menu builds the same value.
struct Request: Equatable {
    enum Verb: String {
        /// Extract next to each archive, with no window unless one is needed.
        case extract
        /// Compress with the defaults, with no panel.
        case compress
        /// Compress with the defaults, onto the pasteboard.
        case compressCopy = "compress-copy"
        /// Open the 压缩… panel.
        case compressPanel = "compress-panel"
    }

    static let scheme = "oru"

    let verb: Verb
    let files: [URL]

    init(verb: Verb, files: [URL]) {
        precondition(!files.isEmpty, "a request names at least one file")
        precondition(files.allSatisfy(\.isFileURL), "a request names files: \(files)")
        self.verb = verb
        self.files = files
    }

    /// nil when `url` is not a request this app makes.
    init?(url: URL) {
        guard url.scheme == Self.scheme,
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let verb = c.host.flatMap(Verb.init(rawValue:)),
              let items = c.queryItems, !items.isEmpty,
              items.allSatisfy({ $0.name == "file" && ($0.value?.hasPrefix("/") ?? false) })
        else { return nil }
        self.verb = verb
        files = items.map { URL(fileURLWithPath: $0.value!) }
    }

    var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme
        c.host = verb.rawValue
        c.queryItems = files.map { URLQueryItem(name: "file", value: $0.path) }
        guard let url = c.url else { fatalError("cannot form a request URL from \(files)") }
        return url
    }
}
