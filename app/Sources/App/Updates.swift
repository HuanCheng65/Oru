import Combine
import Sparkle

/// Looks for new versions of Oru on GitHub, through Sparkle, and installs
/// them. The feed and the key that signs updates are in Info.plist
/// (SUFeedURL, SUPublicEDKey); scripts/release.sh writes the feed.
@MainActor
final class Updates: ObservableObject {
    static let shared = Updates()

    /// False while a check or an update is under way.
    @Published private(set) var canCheck = false
    @Published var automatic: Bool {
        didSet { controller.updater.automaticallyChecksForUpdates = automatic }
    }

    private let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    private var started = false

    private init() {
        automatic = controller.updater.automaticallyChecksForUpdates
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    }

    /// Begins the daily checks. Called once the user has Oru open: launched
    /// only for a right-click command, it is gone in a moment and has no
    /// window an update could be announced beside.
    func start() {
        #if DEBUG
        // A visual check must not be covered by an update's window.
        if Snapshot.enabled { return }
        #endif
        guard !started else { return }
        started = true
        controller.startUpdater()
    }

    func check() { controller.checkForUpdates(nil) }
}
