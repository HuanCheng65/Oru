import AppKit

/// The license a disk image asks to be agreed to before it is opened.
/// It is stored as classic Mac resources in the image's own property list,
/// one text for each language: `LPic` lists the languages, `TEXT` or `RTF `
/// has each text.
struct DiskLicense: Equatable {
    let text: NSAttributedString

    init(text: NSAttributedString) { self.text = text }

    private struct Resource: Decodable {
        let id: String
        let data: Data
        enum CodingKeys: String, CodingKey { case id = "ID", data = "Data" }
    }
    private struct Fork: Decodable {
        let languages: [Resource]?
        let plain: [Resource]?
        let rich: [Resource]?
        enum CodingKeys: String, CodingKey { case languages = "LPic", plain = "TEXT", rich = "RTF " }
    }
    private struct Properties: Decodable {
        let fork: Fork
        enum CodingKeys: String, CodingKey { case fork = "resource-fork" }
    }

    /// The license of the image at `url`, in the language the user reads
    /// first; nil when it has none.
    static func read(_ url: URL) throws -> DiskLicense? {
        let handle = try FileHandle(forReadingFrom: url)
        // A read-only handle: closing it cannot lose anything.
        defer { try? handle.close() }
        // The image ends in a 512-byte trailer saying where its property list is.
        let size = try handle.seekToEnd()
        guard size >= 512 else { return nil }
        try handle.seek(toOffset: size - 512)
        guard let trailer = try handle.read(upToCount: 512), trailer.count == 512, trailer.prefix(4) == Data("koly".utf8) else { return nil }
        let at = BigEndian(trailer)
        let (offset, length) = (try at.uint64(0xD8), try at.uint64(0xE0))
        guard length > 0 else { return nil }
        guard offset <= size, length <= size - offset else {
            throw EngineError(.truncated, "the image's property list lies outside it")
        }
        try handle.seek(toOffset: offset)
        guard let xml = try handle.read(upToCount: Int(length)) else {
            throw EngineError(.truncated, "the image's property list cannot be read")
        }
        return try license(in: PropertyListDecoder().decode(Properties.self, from: xml).fork)
    }

    /// The license of an encrypted image, whose property list is encrypted
    /// with the rest: only the system's own tool reads it.
    static func read(_ url: URL, password: String) throws -> DiskLicense? {
        let r = try DiskImage.run("/usr/bin/hdiutil", ["udifderez", "-xml", "-stdinpass", url.path], input: Data(password.utf8))
        guard r.status == 0 else { throw EngineError(.other, "hdiutil udifderez: \(r.err)") }
        return try license(in: PropertyListDecoder().decode(Fork.self, from: r.out))
    }

    private static func license(in fork: Fork) throws -> DiskLicense? {
        guard let list = fork.languages?.first else { return nil }

        // The default language, a count, then for each language its code,
        // its resources' number above 5000, and a flag.
        let l = BigEndian(list.data)
        let preset = try l.uint16(0)
        let languages = try (0..<Int(try l.uint16(2))).map { i in
            (code: Int(try l.uint16(4 + i * 6)), id: String(5000 + Int(try l.uint16(6 + i * 6))))
        }
        let wanted = Locale.preferredLanguages.lazy.compactMap { tag in
            languages.first { codes(for: Locale.Language(identifier: tag)).contains($0.code) }
        }.first
        guard let chosen = wanted ?? languages.first(where: { $0.code == Int(preset) }) ?? languages.first else {
            throw EngineError(.other, "the image's license lists no language")
        }
        if let rtf = fork.rich?.first(where: { $0.id == chosen.id }) {
            guard let text = NSAttributedString(rtf: rtf.data, documentAttributes: nil) else {
                throw EngineError(.other, "the image's license is not readable as RTF")
            }
            return DiskLicense(text: text)
        }
        guard let plain = fork.plain?.first(where: { $0.id == chosen.id }) else {
            throw EngineError(.other, "the image lists a license in language \(chosen.code) but has no text for it")
        }
        // Meant to be in the language's old Mac encoding, though newer tools
        // write UTF-8, which text in another encoding hardly ever passes for.
        let encoding = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(macEncoding(for: chosen.code)))
        guard let text = String(data: plain.data, encoding: .utf8) ?? String(data: plain.data, encoding: .init(rawValue: encoding)) else {
            throw EngineError(.other, "the image's license is not text in the encoding of language \(chosen.code)")
        }
        return DiskLicense(text: NSAttributedString(string: text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")))
    }

    /// The Script Manager's region codes (verUS…) for a language.
    private static func codes(for language: Locale.Language) -> [Int] {
        switch language.languageCode?.identifier {
        case "zh": language.script == .hanTraditional || language.maximalIdentifier.contains("Hant") ? [53] : [52]
        case "en": [0, 2, 15]
        case "ja": [14]
        case "ko": [51]
        case "fr": [1, 11]
        case "de": [3]
        case "it": [4]
        case "nl": [5]
        case "sv": [7]
        case "es": [8]
        case "da": [9]
        case "pt": [71, 10]
        case "nb", "no": [12]
        case "fi": [17]
        case "ru": [49]
        case "pl": [42]
        case "hu": [43]
        case "cs": [56]
        case "tr": [24]
        case "el": [20]
        default: []
        }
    }

    private static func macEncoding(for region: Int) -> Int {
        switch region {
        case 14: CFStringEncodings.macJapanese.rawValue
        case 51: CFStringEncodings.macKorean.rawValue
        case 52: CFStringEncodings.macChineseSimp.rawValue
        case 53: CFStringEncodings.macChineseTrad.rawValue
        case 49: CFStringEncodings.macCyrillic.rawValue
        case 42, 43, 56: CFStringEncodings.macCentralEurRoman.rawValue
        case 24: CFStringEncodings.macTurkish.rawValue
        case 20: CFStringEncodings.macGreek.rawValue
        default: Int(CFStringBuiltInEncodings.macRoman.rawValue)
        }
    }
}

/// Reads big-endian numbers from untrusted data: past its end is an error.
struct BigEndian {
    let data: Data

    init(_ data: Data) { self.data = data }

    func bytes(_ offset: Int, _ count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset <= data.count, count <= data.count - offset else {
            throw EngineError(.truncated, "\(count) bytes at \(offset) of \(data.count)")
        }
        let start = data.startIndex + offset
        return data[start..<start + count]
    }

    private func number(_ offset: Int, _ count: Int) throws -> UInt64 {
        try bytes(offset, count).reduce(0) { $0 << 8 | UInt64($1) }
    }

    func uint16(_ offset: Int) throws -> UInt16 { UInt16(try number(offset, 2)) }
    func uint32(_ offset: Int) throws -> UInt32 { UInt32(try number(offset, 4)) }
    func uint64(_ offset: Int) throws -> UInt64 { try number(offset, 8) }
}
