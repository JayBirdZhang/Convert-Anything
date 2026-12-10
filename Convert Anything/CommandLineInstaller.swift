import AppKit
import SwiftUI

/// Puts `convert-anything`, and `ca` for short, on the PATH in /usr/local/bin, which every Mac's shells search
/// without setup. That folder belongs to the system, so macOS asks for an administrator's password unless it's
/// already writable. Both are added and removed together, with one password prompt.
///
/// The command is a two-line shell script that runs the app's own executable. (A symlink would be simpler, but
/// macOS then can't tell which app bundle the executable belongs to, and conversions that need the app's
/// resources fail.) It follows app updates; moving the app breaks it until it's installed again.
enum CommandLineInstaller {
    /// Where the command goes. Everything else (the script, the messages) follows from this one line.
    static let folder: URL = {
        #if DEBUG
        // Test builds install somewhere harmless, so they never touch a real install.
        if let path = UserDefaults.standard.string(forKey: "debugCommandLineFolder") { return URL(fileURLWithPath: path) }
        #endif
        return URL(fileURLWithPath: "/usr/local/bin")
    }()
    static let shim = folder.appending(path: CommandLineTool.name)
    static let shortShim = folder.appending(path: CommandLineTool.shortName)

    /// The folder belongs to the system, so changing it takes an administrator's password.
    static var needsPassword: Bool { !FileManager.default.isWritableFile(atPath: folder.path) }

    private static let marker = "# Added by Convert Anything"

    enum State: Equatable {
        case notInstalled
        case installed
        case otherCopy   // Ours, but for a copy of the app somewhere else
        case foreign     // Something else by that name
    }

    static var state: State {
        guard FileManager.default.fileExists(atPath: shim.path) else { return .notInstalled }
        guard let script = try? String(contentsOf: shim, encoding: .utf8), script.contains(marker) else { return .foreign }
        guard script == expectedScript else { return .otherCopy }
        // Installed before the short name existed: "Install…" again adds it.
        return FileManager.default.fileExists(atPath: shortShim.path) ? .installed : .notInstalled
    }

    /// Whether `ca` is ours to write or remove: absent, or one we added. Anything else by that name is left alone.
    private static var shortIsOurs: Bool {
        guard FileManager.default.fileExists(atPath: shortShim.path) else { return true }
        return (try? String(contentsOf: shortShim, encoding: .utf8))?.contains(marker) == true
    }

    private static var executable: URL { Bundle.main.executableURL! }

    private static var expectedScript: String {
        let quoted = "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "#!/bin/sh\n\(marker) (Settings → Command-line tool). It runs the app's converter.\nexec \(quoted) \(CommandLineTool.marker) \"$@\"\n"
    }

    static func install() async throws {
        // Opened straight from a download, macOS runs the app from a random read-only location that disappears.
        guard !executable.path.contains("/AppTranslocation/") else {
            throw ConversionError.failed("Move Convert Anything to your Applications folder first, then install the command.")
        }
        guard state != .foreign else { throw ConversionError.failed("\(shim.path) already exists and isn't Convert Anything's.") }
        let script = FileManager.default.temporaryDirectory.appending(path: "\(CommandLineTool.name)-\(UUID().uuidString)")
        try expectedScript.write(to: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: script) }
        // The short name goes in too, unless another program already uses it ($4 is then empty).
        try await run("/bin/mkdir -p \"$3\" && /usr/bin/install -m 755 \"$1\" \"$2\" && { [ -z \"$4\" ] || /usr/bin/install -m 755 \"$1\" \"$4\"; }",
                      script.path, shim.path, folder.path, shortIsOurs ? shortShim.path : "",
                      prompt: "Convert Anything wants to add the \(CommandLineTool.name) command to \(folder.path), a system folder.")
    }

    static func uninstall() async throws {
        guard [.installed, .otherCopy].contains(state) else { return }
        try await run("/bin/rm -f \"$1\" && { [ -z \"$2\" ] || /bin/rm -f \"$2\"; }", shim.path, shortIsOurs ? shortShim.path : "",
                      prompt: "Convert Anything wants to remove the \(CommandLineTool.name) command from \(folder.path), a system folder.")
    }

    /// Runs a shell command (paths passed as $1, $2, never spliced into it), as an administrator only when
    /// the folder can't be written to as the user. `prompt` is what macOS's password dialog says.
    private static func run(_ script: String, _ arguments: String..., prompt: String) async throws {
        let writable = !needsPassword
        let failure = "Couldn't change \(folder.path)."
        try await background {
            let process = Process()
            if writable {
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", script, "sh"] + arguments
            } else {
                // AppleScript's own password prompt. The prompt, command and paths go in as arguments and are
                // quoted there.
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = [
                    "-e", "on run argv",
                    "-e", "set command to \"/bin/sh -c \" & quoted form of item 2 of argv & \" sh\"",
                    "-e", "repeat with value in rest of rest of argv",
                    "-e", "set command to command & \" \" & quoted form of (contents of value)",
                    "-e", "end repeat",
                    "-e", "do shell script command with prompt (item 1 of argv) with administrator privileges",
                    "-e", "end run",
                    prompt, script,
                ] + arguments
            }
            let errors = Pipe()
            process.standardError = errors
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                if message.contains("-128") { throw ConversionError.cancelled }   // The password prompt was cancelled
                throw ConversionError.failed(message.isEmpty ? failure : message)
            }
        }
    }
}

/// The Settings row: how to use the command, whether it's installed, and the button that installs or removes it.
struct CommandLineToolRow: View {
    @State private var state = CommandLineInstaller.state
    @State private var error: String?
    @State private var working = false
    /// Why macOS is about to ask for a password, shown from the press until it's done.
    @State private var why: String?

    /// The command that explains the rest, kept on one line: no-break spaces, and a word joiner after each hyphen
    /// so it can't wrap at "convert-".
    private static let helpCommand = "\(CommandLineTool.shortName) --help"
        .replacingOccurrences(of: "-", with: "-\u{2060}").replacingOccurrences(of: " ", with: "\u{00A0}")

    var body: some View {
        SettingRow("Command-line tool", detail: detail, help: help) {
            Group {
                if state == .installed {
                    OnStateControl(on: "Installed", off: "Remove") { Task { await change(install: false) } }
                } else {
                    Button { Task { await change(install: true) } } label: { controlText("Install…") }
                }
            }
            .disabled(working)
        }
        .onAppear { state = CommandLineInstaller.state }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state = CommandLineInstaller.state
        }
    }

    private var detail: String {
        if let why { return why }
        if let error { return error }
        switch state {
        case .installed, .notInstalled: return "In Terminal: \(Self.helpCommand)"   // It shows how, with examples
        case .otherCopy: return "Runs another copy. Install again to use this one."
        case .foreign: return "\(CommandLineInstaller.shim.path) is already taken"
        }
    }

    private var help: String {
        state == .installed ? "" : "It goes in \(CommandLineInstaller.folder.path), a system folder, so macOS may ask for your password."
    }

    private func change(install: Bool) async {
        working = true
        error = nil
        let folder = CommandLineInstaller.folder.path
        if CommandLineInstaller.needsPassword {
            why = install ? "The command goes in \(folder), a system folder, so macOS asks for your password."
                : "\(folder) is a system folder, so macOS asks for your password."
        }
        defer { working = false; why = nil; state = CommandLineInstaller.state }
        do {
            if install { try await CommandLineInstaller.install() } else { try await CommandLineInstaller.uninstall() }
        } catch ConversionError.cancelled {
        } catch {
            self.error = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
