import SwiftUI
import UniformTypeIdentifiers

/// Settings, laid out like System Settings: short labels, the controls on the right, details on hover.
struct SettingsView: View {
    @Bindable var model: AppModel
    let back: () -> Void
    @Bindable private var updates = Updates.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Temporary: lets the button looks be tried side by side in a Debug build. Remove once one is chosen.
    @AppStorage("mockButtonLook") private var buttonLook = ButtonLook.bordered
    @AppStorage("mockBorderlessDropdowns") private var borderlessDropdowns = false

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Settings", back: back)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    #if DEBUG
                    mockupSwitcher
                    #endif
                    folders
                    conversions
                        .modifier(DropdownLook(borderless: borderlessDropdowns))
                    Card(title: "General") {
                        SettingRow("Notify when done") {
                            Toggle("Notify when done", isOn: $model.showNotifications)
                        }
                        CardDivider()
                        SettingRow("Open at login") {
                            Toggle("Open at login", isOn: $model.launchAtLogin)
                        }
                    }
                    Card(title: "Updates") {
                        SettingRow("Check automatically", help: "Look for a new version about once a day and offer to install it.") {
                            Toggle("Check automatically", isOn: $updates.checksAutomatically)
                        }
                        CardDivider()
                        versionRow
                    }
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
    }

    #if DEBUG
    private var mockupSwitcher: some View {
        Card(title: "Mockup (Debug only)") {
            SettingRow("Check Now look") {
                Picker("Check Now look", selection: $buttonLook) {
                    ForEach(ButtonLook.allCases, id: \.self) { controlText($0.title).tag($0) }
                }
            }
            CardDivider()
            SettingRow("Borderless dropdowns") {
                Toggle("Borderless dropdowns", isOn: $borderlessDropdowns)
            }
        }
    }
    #endif

    @ViewBuilder private var versionRow: some View {
        if buttonLook == .row {
            CardRowButton { updates.checkNow() } label: {
                Text("Check for Updates").foregroundStyle(Color.accentColor)
                Spacer()
                Text("Version \(updates.version)").foregroundStyle(.secondary)
            }
        } else {
            SettingRow("Version \(updates.version)") { checkNowButton }
        }
    }

    @ViewBuilder private var checkNowButton: some View {
        let action = { updates.checkNow() }
        switch buttonLook {
        case .bordered, .row:
            Button(action: action) { controlText("Check Now") }
        case .link:
            Button(action: action) { controlText("Check Now") }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.accentColor)
        case .hover:
            Button(action: action) { controlText("Check Now") }
                .buttonStyle(HoverFillButtonStyle())
        case .pill:
            Button(action: action) { controlText("Check Now") }
                .buttonStyle(TintedPillButtonStyle())
        case .icon:
            Button(action: action) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Check for updates")
            .accessibilityLabel("Check Now")
        }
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
            SettingRow("Originals", help: "Move to Trash keeps a backup you can restore by renaming the file back (or ⌘Z in Finder).") {
                Picker("Originals", selection: $model.originals) {
                    ForEach(OriginalsMode.allCases, id: \.self) { controlText($0.title).tag($0) }
                }
            }
            CardDivider()
            SettingRow("Quality", help: "Smaller files: lower-quality photos (resized to at most 2560 px), audio and video (at most 1080p). Documents aren't affected.") {
                Picker("Quality", selection: $model.quality) {
                    ForEach(Quality.allCases, id: \.self) { controlText($0.title).tag($0) }
                }
            }
            CardDivider()
            SettingRow("PDF to PowerPoint", help: "Editable text: text you can change, laid over the page's images and shapes. Page pictures: each page as an exact, non-editable image.") {
                Picker("PDF to PowerPoint", selection: $model.editableSlides) {
                    controlText("Editable text").tag(true)
                    controlText("Page pictures").tag(false)
                }
            }
            CardDivider()
            SettingRow("Export every page", detail: "PDFs and slides renamed to an image",
                       help: "When a multi-page PDF or presentation is renamed to an image format, save every page as an image in a folder. Off: only the first page.") {
                Toggle("Export every page", isOn: $model.exportAllPages)
            }
            CardDivider()
            SettingRow("Combine PDFs", detail: "Files renamed to .pdf together",
                       help: "When several files are renamed to .pdf at once, merge them into a single Combined.pdf in name order.") {
                Toggle("Combine PDFs", isOn: $model.combinePDFs)
            }
        }
    }
}

/// Text inside a dropdown or button, at the size of the labels. The font has to be on the text itself:
/// small controls ignore one set from outside.
private func controlText(_ text: String) -> Text {
    Text(text).font(.system(size: 12))
}

/// A label (and optional second line) on the left, its control on the right.
private struct SettingRow<Control: View>: View {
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
                Text(title)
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

/// A watched folder, highlighted under the pointer. The remove button turns red when it's the one hovered.
private struct FolderRow: View {
    let path: String
    let displayPath: String
    let remove: () -> Void
    @State private var hovering = false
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
            .help("Stop watching this folder")
            .accessibilityLabel("Stop Watching")
            .onHover { hoveringRemove = $0 }
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .hoverHighlight(hovering)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .animation(.easeOut(duration: 0.12), value: hoveringRemove)
    }
}

/// A whole card row that's a button, with the same pointer highlight as the rows above it.
private struct CardRowButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                label
                Spacer()
            }
            .padding(.horizontal, 8)
            .frame(height: 32)
            .contentShape(Rectangle())
            .hoverHighlight(hovering)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

// MARK: Button looks being tried out (temporary)

enum ButtonLook: String, CaseIterable {
    case bordered, link, hover, pill, icon, row
    var title: String {
        switch self {
        case .bordered: "1 · Bordered (current)"
        case .link: "2 · Accent text"
        case .hover: "3 · Fill on hover"
        case .pill: "4 · Tinted pill"
        case .icon: "5 · Icon only"
        case .row: "6 · Whole row"
        }
    }
}

/// Plain text at rest; the rows' soft highlight behind it under the pointer.
private struct HoverFillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { HoverFillLabel(configuration: configuration) }

    private struct HoverFillLabel: View {
        let configuration: Configuration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary.opacity(hovering || configuration.isPressed ? 1 : 0),
                            in: RoundedRectangle(cornerRadius: 5))
                .opacity(configuration.isPressed ? 0.7 : 1)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}

/// Accent text on a faint accent capsule.
private struct TintedPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(configuration.isPressed ? 0.22 : 0.12), in: Capsule())
            .contentShape(Capsule())
    }
}

/// Dropdowns as plain text with the ⌃⌄ arrows, or the standard bordered pop-up.
private struct DropdownLook: ViewModifier {
    let borderless: Bool
    func body(content: Content) -> some View {
        if borderless { content.buttonStyle(.borderless) } else { content }
    }
}

/// The hairline between rows of a card, inset like System Settings.
struct CardDivider: View {
    var body: some View { Divider().padding(.leading, 12) }
}
