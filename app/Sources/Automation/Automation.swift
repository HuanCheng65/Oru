import AppKit
import Combine

/// Extracting and compressing for a shortcut: with no window and nobody to
/// ask. What a window would ask is settled as the user most likely would
/// (a name already taken gets a number), and where only the user can say,
/// the shortcut stops with the reason.
@MainActor
enum Automation {
    struct Failure: Error, CustomLocalizedStringResourceConvertible {
        let message: String
        var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: message) }

        init(_ message: String) { self.message = message }

        init(_ p: ArchiveSession.Problem) {
            message = [p.title, p.message].compactMap { $0 }.joined(separator: String(localized: "problem.separator", defaultValue: ". ",
                                                                                      comment: "Between what went wrong and why"))
        }
    }

    /// Sessions at work, to be stopped if the app quits.
    private(set) static var sessions: [ArchiveSession] = []
    /// Actions at work: a launch made only for them ends with the last.
    private(set) static var running = 0

    /// Runs one action. The app was maybe launched for it.
    static func run<T>(_ body: () async throws -> T) async rethrows -> T {
        running += 1
        AppDelegate.shared.automationStarted()
        defer {
            running -= 1
            AppDelegate.shared.automationEnded()
        }
        return try await body()
    }

    /// Waits for one result, whichever callback brings it first.
    private final class Outcome<T> {
        private var continuation: CheckedContinuation<T, Error>?
        var watching: AnyCancellable?

        init(_ c: CheckedContinuation<T, Error>) { continuation = c }

        var isOpen: Bool { continuation != nil }

        func settle(_ r: Result<T, Error>) {
            continuation?.resume(with: r)
            continuation = nil
            watching = nil
        }
    }

    /// Extracts all of `archive`; returns the file or folder made.
    static func extract(_ archive: URL, to folder: URL?, password: String?, progress: @escaping (Double) -> Void) async throws -> URL {
        let session = ArchiveSession(url: archive, extractImmediately: true)
        session.destination = folder
        session.rememberPassword = false
        sessions.append(session)
        defer {
            session.onClose = nil
            session.close()
            sessions.removeAll { $0 === session }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                let outcome = Outcome<URL>(c)
                var extracted: URL?
                var password = password
                session.onExtracted = { extracted = $0 }
                session.onClose = { outcome.settle(extracted.map(Result.success) ?? .failure(CancellationError())) }
                outcome.watching = session.$phase.sink { _ in
                    // @Published reports before the value is set: read it on the next turn.
                    DispatchQueue.main.async {
                        guard outcome.isOpen else { return }
                        let name = Format.quoted(session.displayName)
                        let fail = { (why: String) in
                            outcome.settle(.failure(Failure(.init(title: String(localized: "Can’t extract \(name)"), message: why, detail: nil))))
                        }
                        switch session.phase {
                        case .loading:
                            break
                        case .extracting(let p):
                            progress(p)
                        case .browsing:
                            // A window would ask whether the names are read
                            // right; here the likeliest reading is taken.
                            if session.encoding?.unsure == true { session.extractAll() }
                        case .password:
                            guard let pw = password else {
                                fail(String(localized: "The password is missing or incorrect."))
                                return
                            }
                            password = nil
                            session.submitPassword(pw)
                        case .conflict:
                            session.resolveConflict(.keepBoth)
                        case .caseCollision:
                            session.extractRenamingCaseCollisions()
                        case .lowSpace:
                            fail(String(localized: "There isn’t enough disk space."))
                        case .license:
                            fail(String(localized: "Open it in Oru to read and accept its license agreement."))
                        case .problem(let p):
                            outcome.settle(.failure(Failure(p)))
                        case .extractedPartly(let damaged, _):
                            outcome.settle(.failure(Failure(.init(title: name, message: ArchiveSession.leftOutText(damaged.count), detail: nil))))
                        case .saving, .testing, .tested, .installing, .appRunning, .installDenied, .installed, .installedFonts,
                             .choosingFonts, .merging, .mergeClash, .salvaging, .salvaged, .ejectBusy:
                            preconditionFailure("a shortcut only extracts: \(session.phase)")
                        }
                    }
                }
                session.load()
            }
        } onCancel: {
            Task { @MainActor in session.close() }
        }
    }

    /// Compresses `sources` into one archive; returns it, or its volumes.
    static func compress(_ sources: [URL], preset: CompressPreset, name: String?, to folder: URL?, password: String?,
                         progress: @escaping (Double) -> Void) async throws -> [URL] {
        let model = CompressModel(sources: sources, preset: preset, folder: folder)
        defer { model.windowClosed() }
        if let name { model.name = name }
        if let password {
            guard !model.options.format.isTar else { throw Failure(String(localized: "TAR doesn’t support passwords")) }
            model.options.usePassword = true
            model.password = password
        }
        guard !model.needsPassword || !model.password.isEmpty else {
            throw Failure(String(localized: "The preset \(Format.quoted(preset.name)) needs a password."))
        }
        guard !model.name.contains("/") else { throw Failure(String(localized: "Names can’t contain “/”.")) }
        guard model.canSubmit else { throw Failure(String(localized: "The name is empty.")) }
        model.direct = true
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                let outcome = Outcome<[URL]>(c)
                model.onDone = { outcome.settle(.success($0)) }
                // Closed with nothing made: cancelled.
                model.onClose = { outcome.settle(.failure(CancellationError())) }
                model.onNeedsUser = {
                    outcome.settle(.failure(Failure(model.leavesNothing
                        ? String(localized: "The preset \(Format.quoted(preset.name)) leaves out every file.")
                        : String(localized: "\(Format.quoted(model.shownPath(model.reminders[0].path))) may contain sensitive information. To go on without being asked, choose in the preset to include or leave out sensitive files."))))
                }
                outcome.watching = model.$phase.sink { _ in
                    DispatchQueue.main.async {
                        guard outcome.isOpen else { return }
                        switch model.phase {
                        case .editing: break
                        case .compressing(let p): progress(p)
                        case .conflict: model.resolveConflict(.keepBoth)
                        case .onlyInArchive, .made: preconditionFailure("a shortcut never comes to \(model.phase)")
                        case .problem(let p): outcome.settle(.failure(Failure(p)))
                        }
                    }
                }
                model.submit()
            }
        } onCancel: {
            Task { @MainActor in model.cancel() }
        }
    }
}
