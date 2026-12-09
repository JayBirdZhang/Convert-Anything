import AppKit
import Observation
import OSLog
import SwiftUI
import UserNotifications

/// Quiet signs that conversions (and undos) finished: a checkmark (or an exclamation mark) in the menu-bar icon,
/// and a note in the menu when notifications are off, so people who never see banners still know. The same note,
/// snoozed the same way, also points out Finder's Convert to menu when it's off; one note at a time.
@Observable final class CompletionFeedback {
    enum Outcome { case succeeded, failed }
    /// What the idle menu-bar icon shows instead of the prism, if anything.
    private(set) var outcome: Outcome?
    /// The menu shows "Notifications are off" while this is true.
    private(set) var showsNotificationNote = false
    /// The menu shows "Finder's Convert to menu is off" while this is true. Never together with the one above.
    private(set) var showsFinderNote = false

    @ObservationIgnored private var checkTask: Task<Void, Never>?
    /// Notifications about what the icon is showing, taken away when the icon goes back to the prism.
    @ObservationIgnored private var notifications: [String] = []
    @ObservationIgnored private var status: UNAuthorizationStatus?
    @ObservationIgnored private var keyObserver: NSObjectProtocol?
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ConvertAnything", category: "notes")

    private enum Keys {
        static let conversions = "completedConversions"   // Conversions and undos, up to `noteAfter`, then stops being written
        static let snoozedUntil = "notificationNoteSnoozedUntil"
        static let dismissals = "notificationNoteDismissals"
        static let finderSnoozedUntil = "finderNoteSnoozedUntil"
        static let finderDismissals = "finderNoteDismissals"
        static let debugFinderMenu = "debugFinderMenu"       // Debug builds only: on or off
        static let notifyWhenDone = "showNotifications"     // AppModel's "Notify when done" setting
        static let debugStatus = "debugNotificationStatus" // Debug builds only: denied, notDetermined or authorized
    }
    private static let noteAfter = 3
    /// "Not now" hides the note for a week; the third time, for good.
    private static let snooze: TimeInterval = 7 * 24 * 3600
    private static let maxDismissals = 3

    init() {
        // The menu panel becoming key is the menu opening (Welcome.swift relies on the same thing).
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                             object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuOpened() }
        }
    }

    // MARK: Menu-bar icon

    /// A batch was summarized, or something was undone, with `actions` files done. The icon shows `result`
    /// at the same moment as the batch's notification; nil when nothing happened (everything was cancelled).
    /// A success is a checkmark for 2 seconds (a later one restarts the 2 seconds rather than adding a second
    /// checkmark). A failure is an exclamation mark until the menu opens or the next one finishes.
    func completed(_ result: Outcome?, actions: Int) {
        if let result { show(result) }
        let count = defaults.integer(forKey: Keys.conversions)
        if actions > 0, count < Self.noteAfter {
            defaults.set(min(count + actions, Self.noteAfter), forKey: Keys.conversions)
        }
        refreshNote()
    }

    private func show(_ result: Outcome) {
        checkTask?.cancel()
        checkTask = nil
        outcome = result
        guard result == .succeeded else { return }
        checkTask = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }   // Cancelled: a newer one owns the icon
            outcome = nil
            checkTask = nil
            withdrawNotifications()
        }
    }

    /// A notification about a conversion or undo went out. It disappears along with the ✓ (or the !, once the
    /// menu has been opened), so the icon and the banner come and go together.
    func posted(_ id: String) {
        notifications.append(id)
    }

    private func withdrawNotifications() {
        guard !notifications.isEmpty else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: notifications)
        notifications = []
    }

    /// The icon to show instead of the prism, when nothing is converting.
    var icon: NSImage? {
        switch outcome {
        case .succeeded: DoneIcon.check
        case .failed: DoneIcon.exclamation
        case nil: nil
        }
    }

    private func menuOpened() {
        if outcome == .failed {   // They've seen which file failed
            outcome = nil
            withdrawNotifications()
        }
        refreshNote()
    }

    // MARK: Notifications-off note

    func turnOn() {
        if status == .notDetermined {
            Task {
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                await afterRequest()
            }
        } else {
            openNotificationSettings()
        }
    }

    func notNow() {
        snooze(Keys.dismissals, Keys.snoozedUntil)
        showsNotificationNote = false
    }

    func turnOnFinderMenu() {
        FinderMenuRequests.openSettings()
        showsFinderNote = false
    }

    func notNowFinderMenu() {
        snooze(Keys.finderDismissals, Keys.finderSnoozedUntil)
        showsFinderNote = false
    }

    /// "Not now" hides a note for a week; the third time, for good.
    private func snooze(_ dismissals: String, _ snoozedUntil: String) {
        defaults.set(defaults.integer(forKey: dismissals) + 1, forKey: dismissals)
        defaults.set(Date().addingTimeInterval(Self.snooze).timeIntervalSinceReferenceDate, forKey: snoozedUntil)
    }

    private func isSnoozed(_ dismissals: String, _ snoozedUntil: String) -> Bool {
        defaults.integer(forKey: dismissals) >= Self.maxDismissals
            || Date().timeIntervalSinceReferenceDate < defaults.double(forKey: snoozedUntil)
    }

    /// Cheap checks first; asks the system only once a note could actually show. Notifications come first, and
    /// the Finder one waits its turn. Only when the menu opens or something finishes, never on a timer.
    private func refreshNote() {
        let count = defaults.integer(forKey: Keys.conversions)
        guard count >= Self.noteAfter else {
            showsNotificationNote = false
            showsFinderNote = false
            return
        }
        let notifications = !isSnoozed(Keys.dismissals, Keys.snoozedUntil)
            && defaults.object(forKey: Keys.notifyWhenDone) as? Bool ?? true
        let finder = !isSnoozed(Keys.finderDismissals, Keys.finderSnoozedUntil)
        guard notifications || finder else {
            log.notice("Menu notes hidden: both snoozed or dismissed, or Notify when done is off")
            showsNotificationNote = false
            showsFinderNote = false
            return
        }
        Task {
            if notifications { update(to: await Self.currentStatus()) } else { showsNotificationNote = false }
            let shows = finder && !showsNotificationNote
            showsFinderNote = shows ? !(await Self.finderMenuIsOn()) : false
            log.notice("Menu notes after \(count) actions: notifications \(notifications ? "checked" : "skipped", privacy: .public) (status \(self.status?.rawValue ?? -1)), Finder \(finder ? "checked" : "skipped", privacy: .public); showing \(self.showsNotificationNote ? "notifications" : self.showsFinderNote ? "Finder" : "none", privacy: .public)")
        }
    }

    /// Asked off the main thread, so a slow answer from the system can't stall the menu.
    private static func finderMenuIsOn() async -> Bool {
        #if DEBUG
        switch UserDefaults.standard.string(forKey: Keys.debugFinderMenu) {
        case "off": return false
        case "on": return true
        default: break
        }
        #endif
        return await Task.detached(priority: .utility) { FinderMenuRequests.checkEnabled() }.value
    }

    private func update(to status: UNAuthorizationStatus) {
        self.status = status
        showsNotificationNote = status == .denied || status == .notDetermined
    }

    /// No prompt appeared (macOS sometimes won't ask twice): send them to System Settings instead.
    private func afterRequest() async {
        let status = await Self.currentStatus()
        update(to: status)
        if status == .notDetermined { openNotificationSettings() }
    }

    private static func currentStatus() async -> UNAuthorizationStatus {
        #if DEBUG
        switch UserDefaults.standard.string(forKey: Keys.debugStatus) {
        case "denied": return .denied
        case "notDetermined": return .notDetermined
        case "authorized": return .authorized
        default: break
        }
        #endif
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        // Switching an app's notifications off in System Settings can leave it "authorized" with every way of
        // showing them turned off. Nothing would ever be seen, so that counts as off too.
        if settings.authorizationStatus == .authorized, settings.alertSetting != .enabled,
           settings.notificationCenterSetting != .enabled {
            return .denied
        }
        return settings.authorizationStatus
    }

    private func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        let pane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        if let url = URL(string: "\(pane)?id=\(id)"), NSWorkspace.shared.open(url) { return }
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
    }
}

/// Menu-bar icons after conversions finish, drawn like the idle prism (same canvas, stroke weight and
/// round ends) as template images: a checkmark when they worked, an exclamation mark when something failed.
enum DoneIcon {
    static let check: NSImage = {
        let image = NSImage(size: NSSize(width: 22, height: 18), flipped: false) { _ in
            let check = NSBezierPath()
            check.move(to: NSPoint(x: 5.4, y: 9.6))
            check.line(to: NSPoint(x: 9.4, y: 5.2))
            check.line(to: NSPoint(x: 16.6, y: 13.8))
            check.lineWidth = 1.6
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            NSColor.black.setStroke()
            check.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Conversion finished"
        return image
    }()

    static let exclamation: NSImage = {
        let image = NSImage(size: NSSize(width: 22, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let bar = NSBezierPath()
            bar.move(to: NSPoint(x: 11, y: 15.4))
            bar.line(to: NSPoint(x: 11, y: 7.4))
            bar.lineWidth = 1.6
            bar.lineCapStyle = .round
            bar.stroke()
            NSBezierPath(ovalIn: NSRect(x: 10, y: 2.8, width: 2, height: 2)).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "A conversion failed"
        return image
    }()
}

/// One quiet line in the menu: "Notifications are off · Turn On · Not now", or the same for Finder's menu.
struct NotificationNote: View {
    let feedback: CompletionFeedback

    var body: some View {
        if feedback.showsNotificationNote {
            note("bell.slash", "Notifications are off", turnOn: feedback.turnOn, notNow: feedback.notNow)
        } else if feedback.showsFinderNote {
            note("contextualmenu.and.cursorarrow", "Finder's Convert to menu is off",
                 turnOn: feedback.turnOnFinderMenu, notNow: feedback.notNowFinderMenu)
        }
    }

    private func note(_ symbol: String, _ text: String, turnOn: @escaping () -> Void, notNow: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Divider().padding(.horizontal, 16)
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(.secondary)
                Text(text).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                // The highlights reach 5 points past the words without taking up room, so the line fits as before.
                Button("Turn On", action: turnOn).foregroundStyle(Color.accentColor).padding(.horizontal, -5)
                Text("·").foregroundStyle(.tertiary)
                Button("Not now", action: notNow).foregroundStyle(.secondary).padding(.horizontal, -5)
            }
            .font(.panelSmall)
            .buttonStyle(.glide)   // Highlights under the pointer, so they read as buttons (HoverGlide.swift)
            .hoverGlideGroup(reach: 8)
            .lineLimit(1)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)   // 8, less the highlight's 2
        }
    }
}
