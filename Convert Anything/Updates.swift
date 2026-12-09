import AppKit
import Observation
import Sparkle
import UserNotifications

/// Updates through Sparkle. The feed address and the public signing key are in Support/Info.plist; new
/// versions are announced in an appcast.xml attached to the latest GitHub release.
///
/// It looks for a new version once a day. With "Update automatically" on (the default), it's downloaded and
/// installed the next time nothing is converting and the menu isn't open, and a notification says so after the
/// app restarts. Off, a dot on Settings says a new version is ready, and "Update…" installs it.
@Observable final class Updates {
    static let shared = Updates()
    /// Whether the app is in the middle of something an update's restart would interrupt. Set by AppModel.
    static var isBusy: () -> Bool = { false }

    /// The version a scheduled check found and is quietly holding back, until the person looks at it.
    private(set) var availableUpdate: String?

    @ObservationIgnored private let driver = QuietReminders()
    @ObservationIgnored private let installer = InstallWhenIdle()
    @ObservationIgnored private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: installer, userDriverDelegate: driver)

    private init() {
        driver.changed = { [weak self] in self?.availableUpdate = $0 }
        #if DEBUG
        availableUpdate = UserDefaults.standard.string(forKey: "debugUpdateAvailable")
        #endif
        let defaults = UserDefaults.standard
        // Someone who switched off checking in 1.5 doesn't get updates installed without asking. They see the
        // dot instead.
        if defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool == false,
           defaults.object(forKey: "SUAutomaticallyUpdate") == nil {
            defaults.set(false, forKey: "SUAutomaticallyUpdate")
        }
        _ = controller
        updater.automaticallyChecksForUpdates = true
        announceIfUpdated()
    }

    private var updater: SPUUpdater { controller.updater }

    /// Downloads and installs new versions by itself, then says so.
    var updatesAutomatically: Bool {
        get {
            access(keyPath: \.updatesAutomatically)
            return updater.automaticallyDownloadsUpdates
        }
        set {
            withMutation(keyPath: \.updatesAutomatically) { updater.automaticallyDownloadsUpdates = newValue }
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

    /// After an update, a notification says which version this is. Clicking it opens the release notes.
    private func announceIfUpdated() {
        let defaults = UserDefaults.standard
        let last = defaults.string(forKey: "lastRunVersion")
        defaults.set(version, forKey: "lastRunVersion")
        guard let last, last.compare(version, options: .numeric) == .orderedAscending else { return }
        let content = UNMutableNotificationContent()
        content.title = "Updated to Convert Anything \(version)"
        content.body = "Click to see what's new."
        content.userInfo["open"] = releaseNotesURL.absoluteString
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "updated", content: content, trigger: nil))
    }
}

/// An update Sparkle downloaded by itself would otherwise wait until the app quits, which a menu-bar app
/// rarely does. It's installed (and the app restarted) as soon as nothing is converting and no window of ours
/// is in use, checked again every half minute until then.
private final class InstallWhenIdle: NSObject, SPUUpdaterDelegate {
    private var waiting: Task<Void, Never>?

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        waiting?.cancel()
        waiting = Task {
            while Updates.isBusy() || NSApp.windows.contains(where: { $0.isVisible && $0.isKeyWindow }) {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
            immediateInstallHandler()
        }
        return true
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
