import AppIntents
import UniformTypeIdentifiers

/// 快捷指令 › 解压压缩包.
struct ExtractArchivesIntent: ProgressReportingIntent {
    static let title: LocalizedStringResource = "Extract Archives"
    static let description = IntentDescription("Extracts archives and passes on the files or folders.")
    @available(macOS 26.0, *)
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Archives", supportedContentTypes: [.item], inputConnectionBehavior: .connectToPreviousIntentResult)
    var archives: [IntentFile]

    @Parameter(title: "Extract to", description: "If empty, the location chosen in Oru’s settings.", supportedContentTypes: [.folder])
    var folder: IntentFile?

    @Parameter(title: "Password", description: "If empty, the password book is tried.")
    var password: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Extract \(\.$archives)") {
            \.$folder
            \.$password
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        let made = try await Automation.run {
            let files = try archives.map { try $0.onDisk() }
            if let other = files.first(where: { !ArchiveFiles.isArchive($0) }) {
                throw Automation.Failure(String(localized: "\(Format.quoted(other.lastPathComponent)) isn’t an archive."))
            }
            let urls = SplitArchive.wholes(files)
            let dest = try folder?.onDisk()
            progress.totalUnitCount = Int64(urls.count) * 100
            var made: [IntentFile] = []
            for (i, url) in urls.enumerated() {
                let result = try await Automation.extract(url, to: dest, password: password.flatMap { $0.isEmpty ? nil : $0 }) { [progress] p in
                    progress.completedUnitCount = Int64((Double(i) + p) * 100)
                }
                made.append(IntentFile(fileURL: result))
            }
            return made
        }
        return .result(value: made)
    }
}

/// 快捷指令 › 压缩文件.
struct CompressFilesIntent: ProgressReportingIntent {
    static let title: LocalizedStringResource = "Compress Files"
    static let description = IntentDescription("Compresses files and folders into one archive and passes it on.")
    @available(macOS 26.0, *)
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Files", supportedContentTypes: [.item, .folder], inputConnectionBehavior: .connectToPreviousIntentResult)
    var files: [IntentFile]

    @Parameter(title: "Preset", description: "If empty, the default preset.")
    var preset: PresetEntity?

    @Parameter(title: "Name", description: "If empty, the name of the file or folder.")
    var name: String?

    @Parameter(title: "Save to", description: "If empty, the folder the files are in.", supportedContentTypes: [.folder])
    var folder: IntentFile?

    @Parameter(title: "Password")
    var password: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Compress \(\.$files)") {
            \.$preset
            \.$name
            \.$folder
            \.$password
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        let made = try await Automation.run {
            guard !files.isEmpty else { throw Automation.Failure(String(localized: "There are no files to compress.")) }
            let chosen: CompressPreset
            if let preset {
                guard let p = PresetStore.shared.preset(preset.id) else {
                    throw Automation.Failure(String(localized: "The preset \(Format.quoted(preset.name)) no longer exists."))
                }
                chosen = p
            } else {
                chosen = PresetStore.shared.defaultPreset
            }
            progress.totalUnitCount = 100
            return try await Automation.compress(try files.map { try $0.onDisk() }, preset: chosen, name: name.flatMap { $0.isEmpty ? nil : $0 },
                                                     to: try folder?.onDisk(), password: password.flatMap { $0.isEmpty ? nil : $0 }) { [progress] p in
                progress.completedUnitCount = Int64(p * 100)
            }
        }
        return .result(value: made.map { IntentFile(fileURL: $0) })
    }
}

/// A compression preset, as 快捷指令 offers it.
struct PresetEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Preset"
    static let defaultQuery = PresetQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(stringLiteral: name) }
}

struct PresetQuery: EntityQuery {
    @MainActor
    func entities(for ids: [String]) async throws -> [PresetEntity] {
        ids.compactMap(PresetStore.shared.preset).map { PresetEntity(id: $0.id, name: $0.name) }
    }

    @MainActor
    func suggestedEntities() async throws -> [PresetEntity] {
        PresetStore.shared.presets.map { PresetEntity(id: $0.id, name: $0.name) }
    }
}

private extension IntentFile {
    /// Where the file is; one passed on from another action may only be
    /// in memory, and is written to a temporary folder.
    @MainActor
    func onDisk() throws -> URL {
        if let fileURL { return fileURL }
        let url = TempFiles.newFolder().appendingPathComponent((filename as NSString).lastPathComponent)
        try data.write(to: url)
        return url
    }
}
