import AppKit
import Observation
import Sparkle

/// Updates through Sparkle. The feed address and the public signing key are in Support/Info.plist; new
/// versions are announced in an appcast.xml attached to the latest GitHub release.
@Observable final class Updates {
    static let shared = Updates()

    /// The version a scheduled check found and is quietly holding back, until the person looks at it.
    private(set) var availableUpdate: String?

    @ObservationIgnored private let driver = QuietReminders()
    @ObservationIgnored private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: nil, userDriverDelegate: driver)

    private init() {
        driver.changed = { [weak self] in self?.availableUpdate = $0 }
        #if DEBUG
        availableUpdate = UserDefaults.standard.string(forKey: "debugUpdateAvailable")
        #endif
        _ = controller
    }

    private var updater: SPUUpdater { controller.updater }

    /// Looks for a new version about once a day and offers to install it.
    var checksAutomatically: Bool {
        get {
            access(keyPath: \.checksAutomatically)
            return updater.automaticallyChecksForUpdates
        }
        set {
            withMutation(keyPath: \.checksAutomatically) { updater.automaticallyChecksForUpdates = newValue }
        }
    }

    var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// This version's release notes on GitHub (the same notes Sparkle's update window shows).
    var releaseNotesURL: URL {
        URL(string: "https://github.com/JayBirdZhang/Convert-Anything/releases/tag/v\(version)")!
    }

    /// Checks right away and says what it found, even when it's already up to date.
    func checkNow() {
        // A menu-bar app isn't frontmost, so Sparkle's window would open behind other apps.
        NSApp.activate()
        controller.checkForUpdates(nil)
    }
}

/// Sparkle's "gentle reminders": a check Sparkle ran on its own doesn't open a window. It's remembered here
/// and shown as a dot, and the update window opens when the person asks for it.
private final class QuietReminders: NSObject, SPUStandardUserDriverDelegate {
    var changed: (String?) -> Void = { _ in }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        // Held back: note it. Shown by Sparkle (a check the person asked for): nothing to point at.
        changed(handleShowingUpdate ? nil : update.displayVersionString)
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) { changed(nil) }

    func standardUserDriverWillFinishUpdateSession() { changed(nil) }
}
