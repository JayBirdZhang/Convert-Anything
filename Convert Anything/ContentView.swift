import SwiftUI
import UniformTypeIdentifiers

/// The menu-bar panel: a switch for watching, recent conversions, and links to the other pages.
struct ContentView: View {
    nonisolated enum Page { case main, settings, formats }

    @Bindable var model: AppModel
    @State private var page: Page

    init(model: AppModel, page: Page = .main) {
        self.model = model
        _page = State(initialValue: page)
    }

    var body: some View {
        // Pages crossfade while the panel eases to the new one's height.
        ZStack(alignment: .top) {
            pageView(page)
                // Each page at its own height, measured so the panel can grow or shrink to it smoothly.
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: Measure.self) { [page] in Measure(page: page, height: $0.size.height) } action: { resize(to: $0) }
                .id(page)
                .transition(.opacity)
        }
        .frame(width: 340, height: height, alignment: .top)
        .clipped()
        .font(.panelBody)
        // A wash of the window color over the panel's see-through material, so a dark or busy
        // background behind it doesn't show through enough to hurt legibility.
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.55).ignoresSafeArea())
        .background(WindowReader { window in
            panelWindow = window
            if !reduceMotion { window.alphaValue = 0 }   // first open: it's on screen already
            fadeIn(window)
        })
        // Reopening: the panel was made transparent when it closed. Becoming key is the backstop, in case
        // a transparent window doesn't count as visible.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard let window = note.object as? NSWindow, window === panelWindow else { return }
            fadeIn(window)
        }
        // Closing the panel takes it back to the first page, like Control Center. Only the panel itself
        // closing counts: a picker's menu or the folder chooser also take focus, and must leave the page be.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            guard let window = note.object as? NSWindow, window === panelWindow else { return }
            if window.occlusionState.contains(.visible) {
                fadeIn(window)
            } else {
                page = .main
                if !reduceMotion { window.alphaValue = 0 }   // so it fades in when it next opens
            }
        }
    }

    @State private var panelWindow: NSWindow?

    @ViewBuilder private func pageView(_ page: Page) -> some View {
        switch page {
        case .main: main
        case .settings: SettingsView(model: model) { go(to: .main) }
        case .formats: FormatsView { go(to: .main) }
        }
    }

    // MARK: Resizing between pages

    private nonisolated struct Measure: Equatable, Sendable {
        let page: Page
        let height: CGFloat
    }

    /// The panel's height: the current page's, or a step on the way to it. Always set (after the first
    /// measure), because mid-fade both pages are on screen and the panel must not grow to the taller one.
    @State private var height: CGFloat?
    @State private var measuredHeight: CGFloat = 0
    @State private var animatesNextResize = false
    @State private var resizing: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Fades to another page with the panel held at its current height; `resize(to:)` then eases the
    /// height to the new page's over the same time.
    private func go(to newPage: Page) {
        guard newPage != page else { return }
        guard !reduceMotion, measuredHeight > 0 else {
            page = newPage
            return
        }
        height = height ?? measuredHeight
        animatesNextResize = true
        withAnimation(.timingCurve(0.25, 1, 0.5, 1, duration: Self.pageDuration)) { page = newPage }
    }

    /// Quick, and front-loaded (ease-out quart) so it feels snappy rather than slow to settle. The fade and
    /// the height use the same curve so they move together.
    private static let pageDuration = 0.18

    /// Opening the panel fades it in, with the same timing as changing page.
    private func fadeIn(_ window: NSWindow) {
        guard window.alphaValue < 1 else { return }
        guard !reduceMotion else {
            window.alphaValue = 1
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.pageDuration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 1, 0.5, 1)
            window.animator().alphaValue = 1
        }
    }

    private func resize(to measure: Measure) {
        // The page fading out still reports its size; only the current page's counts.
        guard measure.page == page else { return }
        let from = height ?? measuredHeight
        measuredHeight = measure.height
        resizing?.cancel()
        guard animatesNextResize, from > 0, abs(from - measure.height) > 1 else {
            animatesNextResize = false
            height = measure.height
            return
        }
        animatesNextResize = false
        let target = measure.height
        // The menu-bar window follows its content's size but won't animate to it, so step the height
        // frame by frame; each step resizes the window.
        resizing = Task {
            let clock = ContinuousClock()
            let start = clock.now
            let duration = Duration.seconds(Self.pageDuration)
            while !Task.isCancelled {
                let progress = min(1, (clock.now - start) / duration)
                let eased = 1 - pow(1 - progress, 4)
                height = from + (target - from) * eased
                if progress >= 1 { break }
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().padding(.horizontal, 16)
            if model.batches.isEmpty {
                emptyState
            } else {
                recent
            }
            NotificationNote(feedback: model.feedback)
            Divider().padding(.horizontal, 16)
            footer
        }
    }

    /// The other pages and Quit, as one quiet row of labelled icons.
    private var footer: some View {
        HStack(spacing: 4) {
            FooterButton("Formats", symbol: "square.grid.2x2", help: "What can I convert?") { go(to: .formats) }
            FooterButton("Settings", symbol: "gearshape", dot: WhatsNew.shared.showsDot || Updates.shared.availableUpdate != nil) { go(to: .settings) }
            Spacer(minLength: 0)
            FooterButton("Quit", symbol: "power", help: "Quit Convert Anything", shortcut: "q") {
                NSApplication.shared.terminate(nil)
            }
        }
        .hoverGlideGroup()
        .padding(8)
    }

    // Like Control Center's modules: what the switch controls, and what it's doing right now.
    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Convert on rename").fontWeight(.medium)
                // The folders by name when they fit, else just how many.
                ViewThatFits(in: .horizontal) {
                    Text(status(named: true))
                    Text(status(named: false))
                }
                .font(.panelSmall)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(model.watchedFolders.map(displayPath).joined(separator: "\n"))
            }
            Spacer(minLength: 8)
            Toggle("Convert on rename", isOn: $model.isWatching)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func status(named: Bool) -> String {
        let folders = model.watchedFolders
        guard model.isWatching else { return "Off · renamed files are left alone" }
        guard !folders.isEmpty else { return "No folders · add one in Settings" }
        guard named else { return "Watching \(folders.count) folder\(folders.count == 1 ? "" : "s")" }
        return "Watching " + ListFormatter.localizedString(byJoining: folders.map { URL(fileURLWithPath: $0).lastPathComponent })
    }

    /// A rename, as it looks in Finder: the same file before and after its extension changes.
    private var emptyState: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                sampleFile("notes", "md")
                Image(systemName: "arrow.right")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.tertiary)
                sampleFile("notes", "pdf")
            }
            Text("Change a file's extension in Finder to convert it")
                .font(.panelSmall)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .accessibilityElement(children: .combine)
    }

    private func sampleFile(_ name: String, _ ext: String) -> some View {
        VStack(spacing: 4) {
            Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data))
                .resizable()
                .frame(width: 40, height: 40)
            HStack(spacing: 0) {
                Text(name)
                ExtensionTag(ext, emphasized: ext == "pdf").padding(.leading, 1)
            }
            .font(.panelSmall)
        }
    }

    /// Conversions grouped by day, newest first. Redrawn every minute so "2 min ago" stays true.
    private var recent: some View {
        TimelineView(.everyMinute) { context in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(days(now: context.date).enumerated()), id: \.element.id) { index, day in
                        dayHeader(day.title, showsClear: index == 0)
                        ForEach(day.batches) { HistoryRow(batch: $0, model: model, now: context.date) }
                    }
                }
                .hoverGlideGroup()
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func dayHeader(_ title: String, showsClear: Bool) -> some View {
        HStack {
            Text(title).font(.panelHeading).foregroundStyle(.secondary)
            Spacer()
            if showsClear && model.batches.contains(where: { !$0.isActive }) {
                Button("Clear") { model.clearFinished() }
                    .buttonStyle(.borderless)
                    .font(.panelSmall)
                    .help("Clear finished conversions")
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private struct Day: Identifiable {
        let id: Date
        let title: String
        var batches: [Batch]
    }

    /// "Today", "Yesterday", then "Monday, Nov 10".
    private func days(now: Date) -> [Day] {
        let calendar = Calendar.current
        var days: [Day] = []
        for batch in model.batches {
            let start = calendar.startOfDay(for: batch.lastAdded)
            if days.last?.id == start {
                days[days.count - 1].batches.append(batch)
            } else {
                let title = calendar.isDate(start, inSameDayAs: now) ? "Today"
                    : calendar.isDateInYesterday(start) ? "Yesterday"
                    : start.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
                days.append(Day(id: start, title: title, batches: [batch]))
            }
        }
        return days
    }
}

/// "Just now", "12 min ago", or the time of day once it's an hour or more ago (the day is in the header).
func timeLabel(_ date: Date, now: Date) -> String {
    let seconds = now.timeIntervalSince(date)
    if seconds < 60 { return "Just now" }
    if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
    return date.formatted(date: .omitted, time: .shortened)
}

/// "~/Documents" rather than "/Users/name/Documents".
func displayPath(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
}

// MARK: - Pieces shared by the pages

/// The title bar of a secondary page, with a way back.
struct PageHeader: View {
    let title: String
    let back: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                Button(action: back) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)   // Esc goes back before it closes the panel
                .help("Back")
                .accessibilityLabel("Back")
                Text(title).fontWeight(.medium)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            Divider().padding(.horizontal, 16)
        }
    }
}

/// A titled group of rows on a rounded background, like a section in System Settings.
struct Card<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.panelHeading)
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
            VStack(alignment: .leading, spacing: 0) { content }
                .background(.quinary, in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

extension Font {
    // The panel's type: the system's own 13 and 11 point sizes. Text without a font of its own gets
    // `panelBody` from ContentView.
    static let panelBody = Font.system(size: 13)
    static let panelSmall = Font.system(size: 11)
    /// Section titles: "Watched folders", "Today". Small but heavy, so they don't compete with row labels.
    static let panelHeading = Font.system(size: 11, weight: .semibold)
}

/// A file extension as a small mono tag, the one place the app shows formats: ".heic", ".pdf".
/// The emphasized one is the extension a file is becoming, and it takes its kind's colour from the
/// app icon's spectrum: white light goes into the prism, colour comes out.
struct ExtensionTag: View {
    let ext: String
    var emphasized = false

    init(_ ext: String, emphasized: Bool = false) {
        self.ext = ext.lowercased()
        self.emphasized = emphasized
    }

    var body: some View {
        let kind = emphasized ? Format(fileExtension: ext)?.kind : nil
        Text("." + ext)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(kind.map { AnyShapeStyle($0.ink) } ?? (emphasized ? AnyShapeStyle(.primary) : AnyShapeStyle(.primary.opacity(0.75))))   // plain tags darker than .secondary, to stay legible
            .padding(.horizontal, 4)
            .frame(height: 16)
            .background(kind.map { AnyShapeStyle($0.wash) } ?? AnyShapeStyle(.quinary), in: RoundedRectangle(cornerRadius: 4))
    }
}

extension Format.Kind {
    /// The icon's rays, plus violet for audio (the end of a real spectrum).
    private var hue: (light: NSColor, dark: NSColor, base: NSColor) {
        switch self {
        case .image: (NSColor(hex: 0xB0432B), NSColor(hex: 0xF59B87), NSColor(hex: 0xE8644C))
        case .video: (NSColor(hex: 0x925C0E), NSColor(hex: 0xF2C46E), NSColor(hex: 0xF0A836))
        case .spreadsheet: (NSColor(hex: 0x0D7468), NSColor(hex: 0x62D4C4), NSColor(hex: 0x22AE9E))
        case .document: (NSColor(hex: 0x2D5FC0), NSColor(hex: 0x93B6F6), NSColor(hex: 0x4A85E8))
        case .audio: (NSColor(hex: 0x6A47BF), NSColor(hex: 0xBBA5F3), NSColor(hex: 0x8A63E0))
        }
    }

    /// Text colour on the wash: dark in light mode, light in dark mode, so it stays readable.
    var ink: Color {
        let hue = hue
        // Pushed a fifth of the way toward black (light mode) or white (dark mode) for contrast on the wash.
        let light = hue.light.blended(withFraction: 0.2, of: .black) ?? hue.light
        let dark = hue.dark.blended(withFraction: 0.2, of: .white) ?? hue.dark
        return Color(nsColor: NSColor(name: nil) { $0.isDark ? dark : light })
    }

    /// The full-strength colour, for progress bars.
    var tint: Color { Color(nsColor: hue.base) }

    /// The tag's tinted background.
    var wash: Color {
        let base = hue.base
        return Color(nsColor: NSColor(name: nil) { base.withAlphaComponent($0.isDark ? 0.24 : 0.14) })
    }
}

private extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// A small icon-and-label button for the panel's footer, highlighting under the pointer.
struct FooterButton: View {
    let title: String
    let symbol: String
    let help: String
    var shortcut: KeyEquivalent?
    var dot = false
    let action: () -> Void
    @State private var hovering = false

    init(_ title: String, symbol: String, help: String? = nil, shortcut: KeyEquivalent? = nil, dot: Bool = false, action: @escaping () -> Void) {
        self.dot = dot
        self.title = title
        self.symbol = symbol
        self.help = help ?? title
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title)
                    // Something new in the page: a small dot, no words.
                    if dot { NewDot() }
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(Style(hovering: hovering))
        .keyboardShortcut(shortcut.map { KeyboardShortcut($0) })
        .help(help)
        .onHover { hovering = $0 }
    }

    /// Plain, with the panel's highlight, which also shows while pressed (HoverGlide.swift).
    private struct Style: ButtonStyle {
        let hovering: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.hoverGlide(hovering, pressed: configuration.isPressed)
        }
    }
}

/// ".heic → .jpg"
struct ExtensionChange: View {
    let from: String
    let to: String

    var body: some View {
        HStack(spacing: 4) {
            ExtensionTag(from)
            Image(systemName: "arrow.right")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
            ExtensionTag(to, emphasized: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(from.uppercased()) to \(to.uppercased())")
    }
}

/// Hands back the window a view is in, once it's in one.
private struct WindowReader: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView { WindowView(found: found) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowView: NSView {
        let found: (NSWindow) -> Void
        init(found: @escaping (NSWindow) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found(window) }
        }
    }
}
