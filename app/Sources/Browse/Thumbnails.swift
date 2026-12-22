import AppKit
import ImageIO
import SwiftUI

/// Thumbnails of the images shown in the icon views, read from the archive.
///
/// The tiles that come into view ask for theirs; after a short pause the
/// images asked for are extracted together, in one request, as a solid
/// archive decodes its block from the start for every request. Each image
/// is scaled down as it is read and its copy removed at once.
///
/// The engine does one thing per archive at a time, so anything else the
/// window asks of it comes first: `hold` cancels the run in flight, and
/// `release` lets the images still wanted be extracted again.
@MainActor
final class Thumbnails: ObservableObject {
    /// Larger images are not extracted just for a thumbnail.
    static let sizeLimit: UInt64 = 32_000_000
    /// Long side in pixels: the workspace's 64 pt tiles on a Retina screen.
    nonisolated static let pixelSize = 128

    /// Bumped when thumbnails arrive or are dropped, to redraw the tiles.
    @Published private(set) var revision = 0
    /// Thumbnails read and images that could not be, since the last reset.
    private(set) var loaded = 0
    var failures: Int { failed.count }

    private struct Want {
        let node: Node
        let level: String
    }

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 2000
        return c
    }()
    private var wanted: [String: Want] = [:]
    /// Images that could not be read; their icons stay.
    private var failed: Set<String> = []
    /// Images of a run that failed, each tried again on its own: one bad
    /// entry fails the whole request, and must not cost the others theirs.
    private var alone: Set<String> = []
    private var holds = 0
    private var sink: ProgressSink?
    private var pause: Task<Void, Never>?
    private var stopped = false
    /// Bumped by `reset`: a run started before it brings nothing back.
    private var generation = 0
    private unowned let session: ArchiveSession

    init(session: ArchiveSession) {
        self.session = session
    }

    /// What stands in for a node without a thumbnail.
    func icon(for node: Node) -> NSImage { session.icon(for: node) }

    func image(for node: Node) -> NSImage? {
        guard node.isImage, let level = session.levelKey else { return nil }
        return cache.object(forKey: Self.key(level, node.path) as NSString)
    }

    /// A tile showing `node` came into view.
    func request(_ node: Node) {
        guard !stopped, node.isImage, let size = node.size, size <= Self.sizeLimit,
              let level = session.levelKey, !session.needsPassword(for: node) else { return }
        let key = Self.key(level, node.path)
        guard cache.object(forKey: key as NSString) == nil, !failed.contains(key), wanted[key] == nil else { return }
        wanted[key] = Want(node: node, level: level)
        schedule()
    }

    /// Another use of the engine is about to start.
    func hold() {
        holds += 1
        sink?.cancel()
    }

    func release() {
        precondition(holds > 0, "released thumbnails that were not held")
        holds -= 1
        if holds == 0 { schedule() }
    }

    /// The names were read again: the same path may be another file now.
    func reset() {
        sink?.cancel()
        wanted = [:]
        failed = []
        alone = []
        cache.removeAllObjects()
        loaded = 0
        generation += 1
        revision += 1
    }

    /// Items an edit put new files in place of: their images are made again.
    func forget(_ paths: [String]) {
        guard !paths.isEmpty, let level = session.levelKey else { return }
        // A run in flight may be reading what was there.
        sink?.cancel()
        generation += 1
        for p in paths {
            let key = Self.key(level, p)
            cache.removeObject(forKey: key as NSString)
            failed.remove(key)
            alone.remove(key)
            wanted[key] = nil
        }
        revision += 1
    }

    /// The window is closing.
    func stop() {
        stopped = true
        pause?.cancel()
        sink?.cancel()
        wanted = [:]
    }

    private static func key(_ level: String, _ path: String) -> String { level + "\u{0}" + path }

    private func schedule() {
        pause?.cancel()
        pause = Task { [weak self] in
            // Tiles appear one by one as the view scrolls: take them together.
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            self?.start()
        }
    }

    private func start() {
        guard !stopped, holds == 0, sink == nil, let level = session.current, let levelKey = session.levelKey else { return }
        // Tiles of a level left meanwhile ask again if they come back.
        wanted = wanted.filter { $0.value.level == levelKey }
        alone.formIntersection(wanted.keys)
        let batch: [String: Want]
        if let key = alone.first {
            batch = [key: wanted[key]!]
        } else {
            batch = wanted
        }
        guard !batch.isEmpty else { return }
        let nodes = batch.values.map(\.node)
        // Added by an edit not yet saved: read where it is on disk.
        let added = nodes.compactMap { n in n.source.map { (path: n.path, url: $0) } }
        let stored = nodes.filter { $0.entryIndex != nil }
        let dir = TempFiles.newFolder()
        // Not the window's own folder: it is removed here, after the run,
        // whether or not the window is still open.
        let req = ExtractRequest(indices: level.tree.indices(for: stored), dest: dir.path, stripPrefix: "",
                                 password: level.password, quarantineFrom: nil,
                                 // Names that differ only in case get a suffix; those images keep their icons.
                                 renameCaseCollisions: true)
        // No space floor: with little room left the run stops with disk_full.
        let sink = ProgressSink { _ in }
        self.sink = sink
        let handle = level.handle
        // Extracted where they are stored, which an unsaved rename changes.
        let paths = stored.map { (path: $0.path, at: $0.storedPath ?? $0.path) }
        let generation = generation
        Task.detached(priority: .utility) {
            let r = Result { if !paths.isEmpty { try Engine.extract(handle, req, sink: sink) } }
                .map {
                    paths.map { (path: $0.path, image: Self.decode(dir.appendingPathComponent($0.at))) }
                        + added.map { (path: $0.path, image: Self.decode($0.url)) }
                }
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {
                NSLog("Oru: could not remove temporary folder %@: %@", dir.path, error.localizedDescription)
            }
            await MainActor.run { self.finished(r, batch: batch, generation: generation) }
        }
    }

    private func finished(_ r: Result<[(path: String, image: CGImage?)], Error>, batch: [String: Want], generation: Int) {
        sink = nil
        guard generation == self.generation else {
            if !wanted.isEmpty { schedule() }
            return
        }
        switch r {
        case .success(let images):
            let level = batch.values.first!.level
            for (path, image) in images {
                let key = Self.key(level, path)
                wanted[key] = nil
                alone.remove(key)
                if let image {
                    cache.setObject(NSImage(cgImage: image, size: .zero), forKey: key as NSString)
                    loaded += 1
                } else {
                    failed.insert(key)
                    NSLog("Oru: no thumbnail for %@", path)
                }
            }
            revision += 1
        case .failure(let e as EngineError) where e.kind == .cancelled:
            // Held, reset or stopped: what is still wanted is asked for again.
            break
        case .failure(let e as EngineError) where batch.count > 1 && Self.mayBeOneEntry(e.kind):
            // Which image broke the request is not reported: try each alone.
            alone.formUnion(batch.keys)
        case .failure(let error):
            // Thumbnails are a convenience: these images keep their icons,
            // and opening or extracting one reports the error.
            for key in batch.keys {
                wanted[key] = nil
                alone.remove(key)
                failed.insert(key)
            }
            NSLog("Oru: no thumbnails for %d images: %@", batch.count, String(describing: error))
        }
        if !wanted.isEmpty { schedule() }
    }

    /// Errors one damaged entry can cause. The others (a truncated archive,
    /// a missing part, a full disk) fail every image alike, and trying each
    /// alone would decode a solid block once per image for nothing.
    private static func mayBeOneEntry(_ kind: EngineError.Kind) -> Bool {
        switch kind {
        case .other, .unsafePath, .serviceLost: true
        default: false
        }
    }

    nonisolated private static func decode(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }
}

/// An entry's icon in the icon views: its thumbnail once read, for images.
struct EntryIcon: View {
    @ObservedObject var thumbnails: Thumbnails
    let node: Node
    let size: CGFloat

    var body: some View {
        Group {
            if let thumb = thumbnails.image(for: node) {
                Image(nsImage: thumb)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    // A thin edge, as Finder draws round thumbnails, so a
                    // white image does not melt into the window.
                    .overlay(Rectangle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
                    .frame(width: size, height: size)
            } else {
                Image(nsImage: thumbnails.icon(for: node))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size, height: size)
            }
        }
        .onAppear { thumbnails.request(node) }
        // An edit put another file in its place.
        .onChange(of: node) { thumbnails.request(node) }
    }
}
