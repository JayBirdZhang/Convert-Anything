import SwiftUI
import UniformTypeIdentifiers

/// Settings, laid out like System Settings: short labels, the controls on the right, details on hover.
struct SettingsView: View {
    @Bindable var model: AppModel
    let back: () -> Void
    @Bindable private var updates = Updates.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Settings", back: back)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    folders
                    conversions
                    Card(title: "General") {
                        SettingRow("Notify when done") {
                            Toggle("Notify when done", isOn: $model.showNotifications)
                        }
                        CardDivider()
                        SettingRow("Open at login") {
                            Toggle("Open at login", isOn: $model.launchAtLogin)
                        }
                        CardDivider()
                        CommandLineToolRow()
                        CardDivider()
                        FinderMenuRow()
                    }
                    Card(title: "Updates") {
                        SettingRow("Update automatically", help: "When this is off, a dot shows when a new version is ready.") {
                            Toggle("Update automatically", isOn: $updates.updatesAutomatically)
                        }
                        CardDivider()
                        if let ready = updates.availableUpdate {
                            SettingRow("Version \(ready) is ready") {
                                Button { updates.checkNow() } label: { controlText("Update…") }
                                    .buttonStyle(.glide)
                            }
                            CardDivider()
                        }
                        SettingRow("Version \(updates.version)") {
                            HStack(spacing: 6) {
                                // What changed stays one click away even though updates no longer pop up a window,
                                // and stands out after an update until it's opened.
                                let fresh = WhatsNew.shared.highlightsNotes
                                Button {
                                    WhatsNew.shared.notesOpened()
                                    NSWorkspace.shared.open(updates.releaseNotesURL)
                                } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                                        controlText("What's New")
                                        if fresh { NewDot() }
                                    }
                                }
                                .buttonStyle(.glide)
                                .foregroundStyle(fresh ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                                Button { updates.checkNow() } label: { controlText("Check Now") }
                            }
                        }
                    }
                    BugReportCard(model: model)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                // Between the panel's 13 and 11 points: a whole page of 13 looks large beside the other pages.
                .font(.system(size: 12))
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .frame(maxHeight: 520)
            .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { WhatsNew.shared.settingsOpened() }
        .onDisappear { WhatsNew.shared.settingsClosed() }
    }

    private var folders: some View {
        Card(title: "Watched folders") {
            ForEach(model.watchedFolders, id: \.self) { path in
                VStack(spacing: 0) {
                    FolderRow(path: path, displayPath: displayPath(path)) {
                        withAnimation(listAnimation) { model.removeFolder(path) }
                    }
                    CardDivider()
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
            CardRowButton {
                withAnimation(listAnimation) { model.addFolder() }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 16, height: 16)
                Text("Add Folder…")
            }
            .foregroundStyle(Color.accentColor)
        }
    }

    /// Rows slide in and out as folders are added and removed; a plain fade with Reduce Motion on.
    private var listAnimation: Animation? {
        reduceMotion ? .easeOut(duration: 0.15) : .snappy(duration: 0.25)
    }

    private var conversions: some View {
        Card(title: "Conversions") {
            SettingRow("Originals", help: "What happens to the file you converted. “Keep privately” lets “Undo” bring it back for a while.") {
                FittedPicker("Originals", selection: $model.originals,
                             options: OriginalsMode.allCases.map { ($0, $0.title) })
            }
            if model.originals == .backup {
                CardDivider()
                SettingRow("Keep originals for", help: "How long “Undo” works. Then they're deleted.") {
                    FittedPicker("Keep originals for", selection: $model.keepOriginalsDays,
                                 options: OriginalsBackup.durations.map { ($0, OriginalsBackup.describe(days: $0)) })
                }
                CardDivider()
                KeptOriginalsRow()
            }
            CardDivider()
            SettingRow("Quality", help: "“Smaller files” lowers the quality of photos, audio and video. Documents stay the same.") {
                FittedPicker("Quality", selection: $model.quality,
                             options: Quality.allCases.map { ($0, $0.title) })
            }
            CardDivider()
            SettingRow("PDF to PowerPoint", help: "“Editable text”: you can change the words. “Page pictures”: looks exactly like the PDF, but can't be edited.") {
                FittedPicker("PDF to PowerPoint", selection: $model.editableSlides,
                             options: [(true, "Editable text"), (false, "Page pictures")])
            }
            CardDivider()
            SettingRow("Combine files into one PDF",
                       help: "Files renamed to .pdf at the same time become one PDF.") {
                Toggle("Combine files into one PDF", isOn: $model.combinePDFs)
            }
            CardDivider()
            SettingRow("Combine files into one audiobook",
                       help: "Files renamed to .m4b at the same time become one audiobook.") {
                Toggle("Combine files into one audiobook", isOn: $model.combineAudiobooks)
            }
        }
    }
}

/// Text inside a dropdown or button, at the size of the labels. The font has to be on the text itself:
/// small controls ignore one set from outside.
func controlText(_ text: String) -> Text {
    Text(text).font(.system(size: 12))
}

/// How much space the privately kept originals take, with a way to free it at once. The size is worked out
/// only while Settings is showing, off the main thread, so it costs nothing the rest of the time.
private struct KeptOriginalsRow: View {
    @State private var size: Int64?

    var body: some View {
        SettingRow("Kept originals", detail: detail,
                   help: "“Clear Now” frees the space, but “Undo” won't work for them.") {
            Button { clear() } label: { controlText("Clear Now") }
                .disabled((size ?? 0) == 0)
        }
        .task { await measure() }
    }

    private var detail: String {
        guard let size else { return "Measuring…" }
        return size == 0 ? "None" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    private func measure() async {
        size = await Task.detached(priority: .utility) { OriginalsBackup.size() }.value
    }

    private func clear() {
        Task {
            await Task.detached(priority: .userInitiated) { OriginalsBackup.removeAll() }.value
            await measure()
        }
    }
}

/// Whether Finder's right-click "Convert to" menu is on. It's turned on and off in System Settings, which can't
/// tell the app when it changes, so this looks again when Settings appears and whenever the app becomes active.
private struct FinderMenuRow: View {
    @State private var isEnabled = FinderMenuRequests.isEnabled

    var body: some View {
        SettingRow("Finder menu", help: "Right-click a file and choose “Convert to”. It's switched "
                       + (isEnabled ? "off" : "on") + " in System Settings, which this opens.") {
            if isEnabled {
                OnStateControl(on: "On", off: "Turn Off…") { FinderMenuRequests.openSettings() }
            } else {
                Button { FinderMenuRequests.openSettings() } label: { controlText("Turn On…") }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            isEnabled = FinderMenuRequests.isEnabled
        }
        .onAppear { isEnabled = FinderMenuRequests.isEnabled }
    }
}

/// A setting that's on or installed: a quiet green "✓ On" that turns into the way to switch it off ("Turn Off…")
/// under the pointer, and does that when pressed. The two labels crossfade with a slight slide and blur
/// (a plain fade with Reduce Motion), and the highlight resizes to fit the label that's showing.
struct OnStateControl: View {
    let on: String
    let off: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .trailing) {
                // Both labels, unseen, so the control keeps the wider one's width: the row doesn't move, and the
                // pointer stays over the control when the label under it gets narrower.
                ZStack { onLabel; offLabel }.modifier(Inset()).hidden()
                // The label that's showing, right-aligned so it lines up with the controls above, with the
                // highlight fitted around it. The other one takes no width while it fades out.
                ZStack(alignment: .trailing) {
                    onLabel.modifier(Swap(shown: !hovering, slide: reduceMotion ? 0 : -3))
                    offLabel.modifier(Swap(shown: hovering, slide: reduceMotion ? 0 : 3))
                }
                .modifier(Inset())
                .hoverHighlight(hovering, cornerRadius: 5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(Pressable(enabled: isEnabled))
        .padding(.trailing, -5)   // The highlight's inset, so the text lines up with the controls above
        .onHover { hovering = $0 && isEnabled }
        .animation(.easeInOut(duration: 0.22), value: hovering)
        .accessibilityLabel(off)
        .accessibilityValue(on)
    }

    /// Green, so it reads as "this is on" rather than as more description.
    private var onLabel: some View {
        (Text(Image(systemName: "checkmark")).font(.system(size: 9, weight: .semibold)) + Text(" " + on).font(.system(size: 12)))
            .foregroundStyle(.green)
    }

    private var offLabel: some View {
        controlText(off).foregroundStyle(.secondary)
    }

    /// The room between the words and the highlight's edge, as in the other buttons (HoverGlide.swift).
    private struct Inset: ViewModifier {
        func body(content: Content) -> some View { content.padding(.horizontal, 5).padding(.vertical, 2) }
    }

    /// One of the two labels: fully there, or faded out, nudged to the side it leaves by and blurred, and
    /// taking no width (it spills out to the left, unseen) so the highlight fits the other.
    private struct Swap: ViewModifier {
        let shown: Bool
        let slide: CGFloat
        func body(content: Content) -> some View {
            content
                .fixedSize()
                .opacity(shown ? 1 : 0)
                .offset(y: shown ? 0 : slide)
                .blur(radius: shown || slide == 0 ? 0 : 2)
                .frame(width: shown ? nil : 0, alignment: .trailing)
        }
    }

    /// Dims while pressed, and when it can't be used, like the other buttons.
    private struct Pressable: ButtonStyle {
        let enabled: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(enabled ? (configuration.isPressed ? 0.5 : 1) : 0.4)
        }
    }
}

/// A label (and optional second line) on the left, its control on the right.
struct SettingRow<Control: View>: View {
    let title: String
    var detail: String?
    var help: String?
    @ViewBuilder let control: Control

    init(_ title: String, detail: String? = nil, help: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.help = help
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                SettingTitle(title)
                if let detail {
                    Text(detail)
                        .font(.system(size: 10.5))   // a step under its label, so the pair reads as title and note
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control
                .labelsHidden()
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 36)
        .help(help ?? "")
    }
}

/// A watched folder. Only its remove button reacts to the pointer, turning red.
private struct FolderRow: View {
    let path: String
    let displayPath: String
    let remove: () -> Void
    @State private var hoveringRemove = false

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(for: .folder))
                .resizable()
                .frame(width: 16, height: 16)
            Text(displayPath)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(path)
            Spacer(minLength: 4)
            Button(action: remove) {
                Image(systemName: hoveringRemove ? "minus.circle.fill" : "minus.circle")
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(hoveringRemove ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
            .help("Stop watching")
            .accessibilityLabel("Stop Watching")
            .onHover { hoveringRemove = $0 }
            .animation(.easeOut(duration: 0.12), value: hoveringRemove)
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
    }
}

/// A button at the start of a card row, highlighted under the pointer around its own icon and text only.
private struct CardRowButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 8) { label }
                    .padding(.horizontal, 6)
                    .frame(height: 26)
                    .contentShape(Rectangle())
                    .hoverHighlight(hovering)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            Spacer(minLength: 0)
        }
        // 6 here plus 6 inside the highlight lines the icon up with the folder icons above.
        .padding(.horizontal, 6)
        .frame(height: 36)
    }
}

/// A bordered dropdown only as wide as its current choice, so the text sits against the right edge
/// like the other controls. A standard Picker is as wide as its longest option, which leaves a gap.
/// It's the same AppKit pop-up button a Picker uses; a SwiftUI Menu doesn't open inside the panel.
private struct FittedPicker<Value: Hashable>: NSViewRepresentable {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, title: String)]

    init(_ title: String, selection: Binding<Value>, options: [(Value, String)]) {
        self.title = title
        self._selection = selection
        self.options = options.map { (value: $0.0, title: $0.1) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FittedPopUpButton {
        let button = FittedPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .small
        button.font = .systemFont(ofSize: 12)   // The size of the labels, like controlText
        button.target = context.coordinator
        button.action = #selector(Coordinator.changed(_:))
        button.setAccessibilityLabel(title)
        return button
    }

    func updateNSView(_ button: FittedPopUpButton, context: Context) {
        context.coordinator.parent = self
        let titles = options.map(\.title)
        if button.itemTitles != titles {
            button.removeAllItems()
            button.addItems(withTitles: titles)
        }
        if let index = options.firstIndex(where: { $0.value == selection }), button.indexOfSelectedItem != index {
            button.selectItem(at: index)
        }
        button.invalidateIntrinsicContentSize()
    }

    final class Coordinator: NSObject {
        var parent: FittedPicker
        init(_ parent: FittedPicker) { self.parent = parent }

        @objc func changed(_ sender: NSPopUpButton) {
            let index = sender.indexOfSelectedItem
            guard parent.options.indices.contains(index) else { return }
            parent.selection = parent.options[index].value
            sender.invalidateIntrinsicContentSize()
        }
    }
}

/// A pop-up button sized to its selected item rather than its widest one.
final class FittedPopUpButton: NSPopUpButton {
    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        guard let selected = selectedItem?.title, numberOfItems > 1 else { return size }
        let attributes: [NSAttributedString.Key: Any] = [.font: font ?? NSFont.systemFont(ofSize: 12)]
        let width = { (title: String) in ceil((title as NSString).size(withAttributes: attributes).width) }
        let widest = itemTitles.map(width).max() ?? 0
        size.width -= widest - width(selected)
        return size
    }
}

/// The hairline between rows of a card, inset like System Settings.
struct CardDivider: View {
    var body: some View { Divider().padding(.leading, 12) }
}
