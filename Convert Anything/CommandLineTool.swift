import AppKit
import SwiftUI   // For MyApp.main()

/// The app's real entry point. Launched with command-line arguments it converts one file and exits, before
/// any of the menu-bar app is set up (no window, no folder watching, no update check). Otherwise it's the app.
@main enum Entry {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if CommandLineTool.handles(arguments) { CommandLineTool.run(arguments) }
        MyApp.main()
    }
}

/// `convert-anything <input> <output-or-format>`, run by the app's own executable (see `Entry`), so there's
/// no second copy of the converter. It runs as its own process next to a running app: it never touches the
/// app's history, undo records or settings, and the running app ignores the files it writes.
enum CommandLineTool {
    nonisolated static let name = "convert-anything"
    /// The same command, quicker to type. Installed beside the full name unless something else already has it.
    nonisolated static let shortName = "ca"

    private enum Exit: Int32 {
        case success = 0
        case failed = 1   // The conversion itself went wrong, or the input is missing or unreadable
        case usage = 2    // Bad arguments, an unknown format, or a conversion that can't be done
    }

    private static let flags: Set<String> = ["-h", "--help", "--list-formats", "--version", "-f", "--force", "--replace", "--quality"]

    /// The installed command (see `CommandLineInstaller`) starts with this, so typing just `convert-anything`
    /// prints help instead of starting a second copy of the menu-bar app.
    nonisolated static let marker = "--cli"

    /// Arguments that ask for the command line. macOS and Xcode pass their own (-NSDocumentRevisionsDebugMode
    /// YES, -AppleLanguages …), always with a single dash, so a file, a double-dash option or -h/-f counts.
    static func handles(_ arguments: [String]) -> Bool {
        guard let first = arguments.first else { return false }
        return !first.hasPrefix("-") || first.hasPrefix("--") || flags.contains(first)
    }

    static func run(_ arguments: [String]) -> Never {
        let arguments = arguments.first == marker ? Array(arguments.dropFirst()) : arguments
        var positional: [String] = []
        var options = HeadlessConversion.Options()
        var listFormats = false
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            switch argument {
            case "-h", "--help": print(usage(for: STDOUT_FILENO), terminator: ""); exit(Exit.success.rawValue)
            case "--version": print(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"); exit(0)
            case "--list-formats": listFormats = true
            case "-f", "--force": options.overwrite = true
            case "--replace": options.replaceOriginal = true
            case "--quality":
                guard index < arguments.count, let quality = Quality(rawValue: arguments[index]) else {
                    fail("--quality takes best, balanced or small.", .usage)
                }
                options.quality = quality
                index += 1
            case "--": positional += arguments[index...]; index = arguments.count
            default:
                if argument.hasPrefix("-") && argument.count > 1 { fail("Unknown option \(argument).", .usage) }
                positional.append(argument)
            }
        }

        if listFormats {
            guard positional.count <= 1 else { fail("--list-formats takes at most one file.", .usage) }
            listTargets(of: positional.first)
        }
        guard positional.count == 2 else {
            if positional.isEmpty { FileHandle.standardError.write(Data(usage(for: STDERR_FILENO).utf8)); exit(Exit.usage.rawValue) }
            fail("Expected an input file and an output file or format. See \(shortName) --help.", .usage)
        }

        let input = URL(fileURLWithPath: positional[0])
        let destination: HeadlessConversion.Destination
        do {
            destination = try parseDestination(positional[1])
        } catch {
            fail(error.localizedDescription + " Run \(shortName) --list-formats to see them all.", .usage)
        }

        let plan: HeadlessConversion.Plan
        do {
            plan = try HeadlessConversion.plan(input, to: destination, options: options)
        } catch let failure as HeadlessConversion.Failure {
            var message = failure.localizedDescription
            if case .exists = failure { message += " Use --force to replace it." }
            fail(message, failure.isUsage ? .usage : .failed)
        } catch {
            fail(error.localizedDescription, .failed)
        }

        // Documents are laid out in an invisible window (WebKit, AppKit's text system) and Keynote, Numbers and
        // Pages are driven by Apple events; both want an application object. Pictures, PDFs and media don't,
        // and skip the cost of connecting to the window server.
        if ![.image, .imageToPDF, .pdfToImage, .media].contains(plan.route) {
            NSApplication.shared.setActivationPolicy(.prohibited)
        }
        cleanUpOnInterrupt()

        Task {
            do {
                let output = try await HeadlessConversion.run(plan, options: options)
                print(output.resolvingSymlinksInPath().path)
                exit(Exit.success.rawValue)
            } catch {
                fail(error.localizedDescription, .failed)
            }
        }
        // Main-actor work (the converter's coordination, WebKit, Apple events) needs the main run loop.
        while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
    }

    /// A path (has a slash or a file name with an extension) or a bare format such as "jpg" or ".pdf".
    private static func parseDestination(_ argument: String) throws -> HeadlessConversion.Destination {
        let ext = (argument as NSString).pathExtension
        if argument.contains("/") || (!ext.isEmpty && !argument.hasPrefix(".")) {
            return .file(URL(fileURLWithPath: argument))
        }
        let typed = argument.hasPrefix(".") ? String(argument.dropFirst()) : argument
        guard let format = Format(fileExtension: typed) else { throw HeadlessConversion.Failure.unknownFormat(typed) }
        return .format(format, fileExtension: typed.lowercased())
    }

    /// With a file: the formats it can become, one per line. Without: every format and what it can become.
    private static func listTargets(of path: String?) -> Never {
        if let path {
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: url.path) else { fail(HeadlessConversion.Failure.missingInput(url).localizedDescription, .failed) }
            guard let format = HeadlessConversion.sourceFormat(of: url) else { fail(HeadlessConversion.Failure.unreadable(url).localizedDescription, .failed) }
            for target in HeadlessConversion.targets(from: format) { print(HeadlessConversion.preferredExtension(target)) }
            exit(Exit.success.rawValue)
        }
        let kinds: [(Format.Kind, String)] = [(.image, "Images"), (.document, "Documents"), (.spreadsheet, "Spreadsheets"),
                                              (.audio, "Audio"), (.video, "Video")]
        for (kind, title) in kinds {
            print(title)
            for format in Format.allCases where format.kind == kind {
                let targets = HeadlessConversion.targets(from: format).map(HeadlessConversion.preferredExtension)
                let name = HeadlessConversion.preferredExtension(format)
                print("  " + name.padding(toLength: 8, withPad: " ", startingAt: 0)
                      + (targets.isEmpty ? "(read only as part of other conversions)" : "→ " + targets.joined(separator: " ")))
            }
        }
        exit(Exit.success.rawValue)
    }

    /// The help text: one screen, under 80 columns. Section titles are bold and what you type is blue (a fixed
    /// one from the 256-colour palette, since the terminal's own "blue" can come out dark or purple and hard to
    /// read), but only when the output is a terminal and NO_COLOR isn't set (https://no-color.org); piped, it's
    /// plain text.
    private static func usage(for stream: Int32) -> String {
        let styled = isatty(stream) != 0 && ProcessInfo.processInfo.environment["NO_COLOR"].map(\.isEmpty) != false
        func bold(_ text: String) -> String { styled ? "\u{1B}[1m\(text)\u{1B}[0m" : text }
        func code(_ text: String) -> String { styled ? "\u{1B}[38;5;33m\(text)\u{1B}[0m" : text }
        /// What to type, a gap that lines the notes up, then what it does.
        func rows(_ pairs: [(String, String)]) -> [String] {
            let width = pairs.map(\.0.count).max()! + 2
            return pairs.map { "  " + code($0.0) + String(repeating: " ", count: width - $0.0.count) + $0.1 }
        }
        var lines = [
            "\(bold(shortName)) (or \(bold(name))) — convert files with Convert Anything",
            "",
            "\(bold("Usage:")) " + code("\(shortName) [options] <file> <format or new file>"),
            "",
            bold("Examples:"),
        ]
        lines += rows([
            ("\(shortName) photo.heic jpg", "photo.jpg in the same folder"),
            ("\(shortName) notes.md ~/Desktop/notes.docx", "a new file where you choose"),
            ("\(shortName) --quality small clip.mov mp4", "a smaller video"),
        ])
        lines += ["", bold("Options:")]
        lines += rows([
            ("--quality <level>", "best, balanced or small (default: the app's)"),
            ("--replace", "move the original to the Trash (no Undo)"),
            ("-f, --force", "replace an output file that already exists"),
            ("--list-formats [file]", "every format, or what this file can become"),
            ("--version", "print the version"),
        ])
        lines += ["", "Exits with 0 when converted, 1 when it failed, 2 for wrong arguments."]
        return lines.joined(separator: "\n") + "\n"
    }

    private static func fail(_ message: String, _ status: Exit) -> Never {
        FileHandle.standardError.write(Data("\(name): \(message)\n".utf8))
        exit(status.rawValue)
    }

    /// Ctrl-C removes the half-finished work folder before quitting.
    private static func cleanUpOnInterrupt() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    HeadlessConversion.activeWorkDirs.forEach { try? FileManager.default.removeItem(at: $0) }
                }
                exit(128 + sig)
            }
            source.resume()
            signalSources.append(source)
        }
    }
    private static var signalSources: [DispatchSourceSignal] = []
}
