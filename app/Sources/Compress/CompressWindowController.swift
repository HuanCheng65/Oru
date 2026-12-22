import AppKit
import Combine
import SwiftUI

@MainActor
final class CompressWindowController: NSWindowController, NSWindowDelegate {
    let model: CompressModel
    var onClosed: ((CompressWindowController) -> Void)?

    init(sources: [URL], copies: Bool = false) {
        // Copied, the archive is not left beside the originals. It stays in
        // its temporary folder for a day, long enough to be pasted.
        model = CompressModel(sources: sources, folder: copies ? TempFiles.newFolder() : nil)
        if copies {
            model.copies = true
            model.onDone = Clipboard.copyFiles
        }
        let panel = MiniPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 300),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.title = String(localized: "Compress")
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(b)?.isHidden = true
        }
        let host = NSHostingController(rootView: CompressView(model: model))
        host.sizingOptions = [.preferredContentSize]
        // The title bar is transparent and empty: no inset, content starts at the top.
        host.safeAreaRegions = []
        panel.contentViewController = host
        super.init(window: panel)
        panel.delegate = self
        panel.onCancel = { [weak model] in model?.cancel() }
        model.onClose = { [weak self] in self?.close() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func showCentered() {
        window?.layoutIfNeeded()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    /// Set while a right-click 压缩 runs with the panel not yet shown.
    private var pendingReveal: AnyCancellable?

    /// For a right-click 压缩: compresses with the default preset and no
    /// panel. It appears when there is something to decide (a password,
    /// sensitive files, a conflict), or after a second to show progress.
    func compressWhenNeeded() {
        guard !model.needsPassword else {
            showCentered()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        model.direct = true
        model.onNeedsUser = { [weak self] in
            // The panel is there to be returned to.
            self?.model.direct = false
            self?.reveal()
        }
        // The first value is the phase before `submit`.
        pendingReveal = model.$phase.dropFirst().sink { [weak self] phase in
            if case .compressing = phase { return }
            DispatchQueue.main.async { self?.reveal() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.reveal() }
        model.submit()
    }

    private func reveal() {
        guard pendingReveal != nil else { return }
        pendingReveal = nil
        showCentered()
        // Finder stays active after a right-click and does not hand over
        // activation, so the cooperative activate() is refused; the user
        // must be able to type a password or press Return here.
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        pendingReveal = nil
        model.windowClosed()
        onClosed?(self)
    }
}
