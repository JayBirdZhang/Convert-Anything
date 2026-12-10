import Observation
import SwiftUI

/// After an update: a small dot on the menu's Settings button, a quiet dot beside each setting that's new
/// since the version whose Settings the person last looked at, and "What's New" standing out until it's clicked. Nothing runs or waits: it's worked out once at
/// launch, and again only when Settings opens.
@Observable final class WhatsNew {
    static let shared = WhatsNew()

    /// The Settings rows each version added, by the title they show. Add a line for each release.
    static let newRows: [(version: String, titles: [String])] = [
        ("1.6", ["Finder menu", "Command-line tool", "Report a bug", "Keep originals for", "Kept originals",
                 "Combine files into one audiobook"]),
    ]

    /// The dot on the Settings button: updated, and Settings not opened since.
    private(set) var showsDot = false
    /// Rows to mark, during one visit to Settings.
    private(set) var marked: Set<String> = []
    /// Settings marks the version with a dot and shows "What's New" in the accent colour: updated, and the release
    /// notes not opened since.
    private(set) var highlightsNotes = false

    @ObservationIgnored private var pending: Set<String> = []
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    private static let key = "settingsSeenVersion"
    private static let notesKey = "releaseNotesSeenVersion"
    /// Settings 1.5 wrote. 1.5 didn't record a version, so any of these means an upgrade; a fresh install has none yet.
    private static let version15Keys = ["watchedFolders", "originals", "moveOriginalsToTrash", "showNotifications",
                                        "quality", "combinePDFs", "editableSlides", "paused"]

    /// Called once, early in launch, before the app's own settings are saved.
    private init() {
        let seen: String
        if let saved = defaults.string(forKey: Self.key) {
            seen = saved
        } else if Self.version15Keys.contains(where: { defaults.object(forKey: $0) != nil }) {
            seen = "1.5"
        } else {
            defaults.set(current, forKey: Self.key)   // Fresh install: nothing is new
            defaults.set(current, forKey: Self.notesKey)
            return
        }
        highlightsNotes = !current.isEmpty && defaults.string(forKey: Self.notesKey) != current
        guard !current.isEmpty, seen.compare(current, options: .numeric) == .orderedAscending else { return }
        pending = Set(Self.newRows.filter {
            seen.compare($0.version, options: .numeric) == .orderedAscending
                && $0.version.compare(current, options: .numeric) != .orderedDescending
        }.flatMap(\.titles))
        showsDot = true   // Even with no new rows, "What's New" is there to point at
    }

    /// The release notes were opened, from Settings or the "Updated to" notification.
    func notesOpened() {
        highlightsNotes = false
        defaults.set(current, forKey: Self.notesKey)
    }

    /// Settings appeared: the dot goes, the version is saved, and the new rows are marked until it closes.
    func settingsOpened() {
        guard showsDot else { return }
        showsDot = false
        marked = pending
        pending = []
        defaults.set(current, forKey: Self.key)
    }

    func settingsClosed() {
        if !marked.isEmpty { marked = [] }
    }
}

/// Something new: a small accent dot, no words. It follows the label it marks, centred on its line: the
/// Settings button in the menu, and each new setting's title.
/// Put it after a text in an HStack aligned on `.firstTextBaseline`, so it sits level with that text.
struct NewDot: View {
    /// How far its centre sits above the baseline: half the lowercase letters' height in the 13-point panel
    /// font, where the eye reads a line's middle. Centred on the line's box, it was level with the capitals
    /// and looked high next to the words.
    private static let lift = NSFont.systemFont(ofSize: 13).xHeight / 2

    var body: some View {
        Circle().fill(Color.accentColor).frame(width: 6, height: 6)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.lift }
            .accessibilityHidden(true)
    }
}

/// A setting's title, with the dot after it while it's new since the last-seen version.
struct SettingTitle: View {
    let title: String
    /// Marked whatever the list of new rows says.
    var isNew = false
    init(_ title: String, isNew: Bool = false) {
        self.title = title
        self.isNew = isNew
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
            if isNew || WhatsNew.shared.marked.contains(title) { NewDot() }
        }
    }
}
