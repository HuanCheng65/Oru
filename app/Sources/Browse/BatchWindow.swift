import AppKit
import Combine
import SwiftUI

/// The window of a batch (prototype BatchRunning/BatchDone). Like a
/// right-click extraction's mini window, it appears only when the batch
/// takes a while, pauses on a question, or ends with archives to handle.
@MainActor
final class BatchWindowController: NSWindowController, NSWindowDelegate {
    let queue: BatchQueue
    private var watching: AnyCancellable?

    init(queue: BatchQueue) {
        self.queue = queue
        let panel = MiniPanel(contentRect: NSRect(x: 0, y: 0, width: Metrics.width, height: 200),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(b)?.isHidden = true
        }
        let host = NSHostingController(rootView: BatchView(queue: queue))
        host.sizingOptions = [.preferredContentSize]
        host.safeAreaRegions = []
        panel.contentViewController = host
        super.init(window: panel)
        panel.title = String(localized: "Extracting Archives")
        panel.delegate = self
        panel.onCancel = { [weak queue] in
            guard let queue else { return }
            if queue.isFinished { queue.dismiss() } else { queue.stop() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// Shows the window after a second of work, at once when a question
    /// or the end with archives to handle comes first.
    func showWhenNeeded() {
        watching = Publishers.CombineLatest(queue.$isFinished, queue.$lowSpace).sink { [weak self] finished, low in
            DispatchQueue.main.async {
                guard let self else { return }
                if low != nil || (finished && !self.queue.held.isEmpty) { self.reveal() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, !self.queue.isFinished else { return }
            self.reveal()
        }
    }

    func reveal() {
        guard let panel = window, !panel.isVisible else {
            window?.makeKeyAndOrderFront(nil)
            return
        }
        panel.layoutIfNeeded()
        if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: vf.midX - size.width / 2, y: vf.midY + vf.height / 6 - size.height / 2))
        }
        panel.makeKeyAndOrderFront(nil)
        // As with a right-click's mini window: Finder keeps activation.
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        if queue.isFinished { queue.dismiss() } else { queue.stop() }
    }
}

private struct BatchView: View {
    @ObservedObject var queue: BatchQueue

    var body: some View {
        VStack(spacing: 0) {
            header
            if let free = queue.lowSpace {
                lowSpace(free)
            } else if !queue.isFinished {
                ProgressView(value: overall)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .padding(EdgeInsets(top: 0, leading: 16, bottom: 10, trailing: 16))
            }
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(queue.isFinished ? queue.held : queue.items) { item in
                        row(item)
                    }
                }
                .padding(EdgeInsets(top: 2, leading: 6, bottom: 8, trailing: 6))
            }
            .frame(maxHeight: 300)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            footer
        }
        .frame(width: Metrics.width)
        .background(.background)
    }

    private var overall: Double {
        guard !queue.items.isEmpty else { return 1 }
        let done = queue.items.reduce(0.0) { sum, item in
            switch item.state {
            case .waiting: sum
            case .running(let p): sum + p
            default: sum + 1
            }
        }
        return done / Double(queue.items.count)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(queue.isFinished ? Color.orange.opacity(0.15) : Color.accentColor.opacity(0.12))
                .frame(width: 32, height: 32)
                .overlay(Image(systemName: queue.isFinished ? "exclamationmark" : "shippingbox")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(queue.isFinished ? Color.orange : Color.accentColor))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 14, leading: 16, bottom: 10, trailing: 16))
    }

    private var title: String {
        if queue.isFinished { return String(localized: "\(queue.held.count) archives need attention") }
        return String(localized: "Extracting \(queue.position) of \(queue.items.count)")
    }

    private var subtitle: String? {
        if queue.isFinished {
            let n = queue.extractedCount
            return n > 0 ? String(localized: "\(n) others extracted") : nil
        }
        return queue.items.first { if case .running = $0.state { return true }; return false }?.name
    }

    private func lowSpace(_ free: UInt64) -> some View {
        let name = queue.items.first { if case .running = $0.state { return true }; return false }?.name ?? ""
        return VStack(alignment: .leading, spacing: 4) {
            Text("Your disk is almost full")
                .font(.system(size: 13, weight: .semibold))
            Text("The full size of \(Format.quoted(name)) isn’t known, and only \(Format.size(free)) is left on the disk.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(EdgeInsets(top: 0, leading: 16, bottom: 10, trailing: 16))
    }

    @ViewBuilder private func row(_ item: BatchQueue.Item) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: Icons.forFile(item.url))
                .resizable()
                .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: item.name)
                    .font(.system(size: 13))
                    .foregroundStyle(item.state == .waiting ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if queue.isFinished, let why = reason(item.state) {
                    Text(why)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing(item)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: queue.isFinished ? 48 : 36)
        .background(RoundedRectangle(cornerRadius: 8).fill(isRunning(item) ? Color.accentColor.opacity(0.07) : .clear))
    }

    private func isRunning(_ item: BatchQueue.Item) -> Bool {
        if case .running = item.state { return true }
        return false
    }

    private func reason(_ state: BatchQueue.State) -> String? {
        switch state {
        case .held(.password): String(localized: "Needs a password")
        case .held(.taken(let name)): String(localized: "\(Format.quoted(name)) already exists")
        case .held(.caseCollision): String(localized: "Duplicate file names")
        case .held(.encoding): String(localized: "File names may be garbled")
        case .held(.license): String(localized: "Has a license agreement")
        case .failed(let message): message
        default: nil
        }
    }

    @ViewBuilder private func trailing(_ item: BatchQueue.Item) -> some View {
        switch item.state {
        case .waiting:
            Text("Waiting").font(.system(size: 12)).foregroundStyle(.secondary)
            Button { queue.remove(item.id) } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Remove \(Format.quoted(item.name)) from the queue"))
            .accessibilityLabel(String(localized: "Remove \(Format.quoted(item.name)) from the queue"))
        case .running(let p):
            Text(p.formatted(.percent.precision(.fractionLength(0))))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(Color.accentColor)
        case .extracted:
            Image(systemName: "checkmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityLabel(String(localized: "Extracted"))
        case .held(let why):
            if queue.isFinished {
                Button(action(why)) { queue.handOver(item.id) }
            } else {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .help(reason(item.state) ?? "")
            }
        case .failed:
            if !queue.isFinished {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .help(reason(item.state) ?? "")
            }
        }
    }

    private func action(_ why: BatchQueue.Hold) -> String {
        switch why {
        case .password: String(localized: "Enter Password…")
        case .taken, .caseCollision: String(localized: "Extract…")
        case .encoding, .license: String(localized: "Open…")
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Spacer()
            if queue.lowSpace != nil {
                Button("Continue Extracting") { queue.continueDespiteLowSpace() }
                Button("Stop") { queue.stop() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else if queue.isFinished {
                Button { queue.dismiss() } label: { Text("OK").frame(minWidth: 36) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Stop") { queue.stop() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .controlSize(.large)
        .buttonBorderShape(.capsule)
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
    }
}
