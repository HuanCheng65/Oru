import AppKit

/// The Finder window a disk image's maker designed: its size, background
/// and where each icon sits, from the `.DS_Store` at the image's top.
struct DiskLayout {
    struct Item: Identifiable {
        /// The file's name at the top of the image.
        let name: String
        /// What Finder shows under the icon.
        let label: String
        let icon: NSImage
        /// The icon's centre, from the window's top left.
        let center: CGPoint
        var id: String { name }
    }

    let size: CGSize
    /// Drawn at its own size from the top left, as Finder does.
    let background: NSImage?
    let color: NSColor?
    let iconSize: CGFloat
    let textSize: CGFloat
    /// Names to the right of the icons rather than under them.
    let labelsBeside: Bool
    let items: [Item]

    /// Nil when the image has no designed window: no `.DS_Store`, or one
    /// that places none of the files shown.
    static func read(_ volume: URL) throws -> DiskLayout? {
        let store = volume.appendingPathComponent(".DS_Store")
        guard Placement.exists(store) else { return nil }
        let records = try FinderStore(Data(contentsOf: store)).records
        var positions: [String: CGPoint] = [:]
        var window: [String: Any]?
        var icons: [String: Any]?
        for r in records {
            switch (r.name, r.code) {
            case (_, "Iloc"):
                let at = BigEndian(r.value)
                // Signed: a file may be placed out of sight above or to the left.
                positions[r.name.precomposedStringWithCanonicalMapping] = CGPoint(
                    x: Double(Int32(bitPattern: try at.uint32(0))), y: Double(Int32(bitPattern: try at.uint32(4))))
            case (".", "bwsp"): window = try PropertyListSerialization.propertyList(from: r.value, format: nil) as? [String: Any]
            case (".", "icvp"): icons = try PropertyListSerialization.propertyList(from: r.value, format: nil) as? [String: Any]
            default: break
            }
        }
        guard let icons, let bounds = (window?["WindowBounds"] as? String).map(NSRectFromString), bounds.width > 0, bounds.height > 28 else {
            return nil
        }
        let number = { (key: String) in (icons[key] as? NSNumber).map { CGFloat($0.doubleValue) } }
        // Finder's own size where the record leaves it out.
        let iconSize = number("iconSize") ?? 64
        let files = try FileManager.default.contentsOfDirectory(at: volume, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let position = { (url: URL) in positions[url.lastPathComponent.precomposedStringWithCanonicalMapping] }
        guard files.contains(where: { position($0) != nil }) else { return nil }
        var picture: NSImage?
        var color: NSColor?
        switch icons["backgroundType"] as? Int {
        case 1:
            color = NSColor(srgbRed: number("backgroundColorRed") ?? 1, green: number("backgroundColorGreen") ?? 1,
                            blue: number("backgroundColorBlue") ?? 1, alpha: 1)
        case 2:
            guard let alias = icons["backgroundImageAlias"] as? Data else {
                throw EngineError(.other, "a picture background without its alias")
            }
            let file = try volume.appendingPathComponent(FinderStore.path(ofAlias: alias)).resolvingSymlinksInPath()
            // The image names the file: it may name only one of its own.
            guard file.path.hasPrefix(volume.resolvingSymlinksInPath().path + "/"), let image = NSImage(contentsOf: file) else {
                throw EngineError(.other, "no background picture at \(file.path)")
            }
            picture = image
        default: break
        }
        // The bounds include the title bar, 22 or 28 points high depending on
        // the macOS the maker used: a picture made to fill the window tells.
        let height = picture.map(\.size.height).flatMap { (22...32).contains(bounds.height - $0) ? $0 : nil } ?? bounds.height - 28
        // Files the maker gave no place go in rows below the designed window.
        let cell = CGSize(width: max(iconSize, 100) + 20, height: iconSize + 60)
        let columns = max(Int(bounds.width / cell.width), 1)
        var unplaced = 0
        let items = files.map { url in
            let center = position(url) ?? {
                defer { unplaced += 1 }
                return CGPoint(x: (CGFloat(unplaced % columns) + 0.5) * cell.width,
                               y: height + CGFloat(unplaced / columns) * cell.height + iconSize / 2 + 10)
            }()
            return Item(name: url.lastPathComponent, label: FileManager.default.displayName(atPath: url.path),
                        icon: Icons.forFile(url), center: center)
        }
        let size = CGSize(width: bounds.width, height: height + CGFloat((unplaced + columns - 1) / columns) * cell.height)
        return DiskLayout(size: size, background: picture, color: color, iconSize: iconSize,
                          textSize: number("textSize") ?? 12, labelsBeside: icons["labelOnBottom"] as? Bool == false, items: items)
    }
}

/// Finder's `.DS_Store`: a "Bud1" block file holding a B-tree of records,
/// each a file's name, a four-letter code and a value.
struct FinderStore {
    struct Record {
        let name: String
        let code: String
        /// The value of a blob; empty for every other type, none of which
        /// says anything about the window.
        let value: Data
    }

    private(set) var records: [Record] = []
    private let data: BigEndian
    private var addresses: [UInt32] = []

    init(_ file: Data) throws {
        data = BigEndian(file)
        guard try data.bytes(4, 4) == Data("Bud1".utf8) else { throw EngineError(.other, "not a .DS_Store") }
        let root = BigEndian(try data.bytes(4 + Int(try data.uint32(8)), Int(try data.uint32(12))))
        let count = Int(try root.uint32(0))
        // The addresses fill whole tables of 256; the names of the trees follow.
        var at = 8 + 4 * ((count + 255) / 256 * 256)
        _ = try root.bytes(0, at)
        addresses = try (0..<count).map { try root.uint32(8 + 4 * $0) }
        var tree: UInt32?
        for _ in 0..<(try root.uint32(at)) {
            let length = Int(try root.bytes(at + 4, 1).first!)
            let name = String(decoding: try root.bytes(at + 5, length), as: UTF8.self)
            let block = try root.uint32(at + 5 + length)
            if name == "DSDB" { tree = block }
            at += 5 + length
        }
        guard let tree else { throw EngineError(.other, "a .DS_Store without its DSDB tree") }
        var visited: Set<UInt32> = []
        try read(try block(tree).uint32(0), &visited)
    }

    private func block(_ i: UInt32) throws -> BigEndian {
        guard i < addresses.count else { throw EngineError(.other, "a .DS_Store names block \(i) of \(addresses.count)") }
        // The low five bits are the size, as a power of two.
        let a = addresses[Int(i)]
        return BigEndian(try data.bytes(Int(a & ~0x1f) + 4, 1 << Int(a & 0x1f)))
    }

    private mutating func read(_ node: UInt32, _ visited: inout Set<UInt32>) throws {
        guard visited.insert(node).inserted else { throw EngineError(.other, "a .DS_Store whose tree loops") }
        let b = try block(node)
        let next = try b.uint32(0)
        var at = 8
        for _ in 0..<(try b.uint32(4)) {
            if next != 0 {
                try read(try b.uint32(at), &visited)
                at += 4
            }
            let length = Int(try b.uint32(at))
            guard let name = String(data: try b.bytes(at + 4, 2 * length), encoding: .utf16BigEndian) else {
                throw EngineError(.other, "a .DS_Store names a file in no valid text")
            }
            at += 4 + 2 * length
            let code = String(decoding: try b.bytes(at, 4), as: UTF8.self)
            let type = String(decoding: try b.bytes(at + 4, 4), as: UTF8.self)
            at += 8
            var value = Data()
            switch type {
            case "long", "shor", "type": at += 4
            case "bool": at += 1
            case "comp", "dutc": at += 8
            case "ustr": at += 4 + 2 * Int(try b.uint32(at))
            case "blob":
                let n = Int(try b.uint32(at))
                value = Data(try b.bytes(at + 4, n))
                at += 4 + n
            default: throw EngineError(.other, "a .DS_Store value of type \(type)")
            }
            records.append(Record(name: name, code: code, value: value))
        }
        if next != 0 { try read(next, &visited) }
    }

    /// The path below its volume of the file a classic alias record points to.
    static func path(ofAlias alias: Data) throws -> String {
        let a = BigEndian(alias)
        // Fields, each a tag and a length, follow a header whose size
        // depends on the version; tag 18 is the path.
        var at = try a.uint16(6) == 2 ? 150 : 58
        while true {
            let tag = Int16(bitPattern: try a.uint16(at))
            let length = Int(try a.uint16(at + 2))
            guard tag != -1 else { throw EngineError(.other, "an alias without a path") }
            if tag == 18 { return String(decoding: try a.bytes(at + 4, length), as: UTF8.self) }
            at += 4 + length + (length & 1)
        }
    }
}
