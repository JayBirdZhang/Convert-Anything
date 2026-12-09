import Foundation
import os
import OSLog

/// What a bug report needs to know about this copy of the app and this Mac, and the one place
/// loggers get their subsystem, so a report can find every entry the app wrote.
nonisolated enum Diagnostics {
    /// The release bundle identifier. Test builds add a suffix (".e2e"), so readers match on this prefix.
    static let subsystem = "io.github.jaybirdzhang.ConvertAnything"

    /// A logger under the app's subsystem, e.g. `Diagnostics.logger("transcription")`.
    static func logger(_ category: String) -> AppLog {
        AppLog(subsystem: Bundle.main.bundleIdentifier ?? subsystem, category: category)
    }

    /// The last lines the app logged, oldest first. A bug report reads these, because asking the system's log
    /// store for them (`OSLogStore`) takes seconds.
    struct Line: Sendable {
        let date: Date
        let category: String
        let level: OSLogEntryLog.Level
        let text: String
    }

    static let remembered = 40
    private static let recent = OSAllocatedUnfairLock(initialState: [Line]())

    static func recentLines() -> [Line] { recent.withLock { $0 } }

    fileprivate static func remember(_ line: Line) {
        recent.withLock { lines in
            lines.append(line)
            if lines.count > remembered { lines.removeFirst(lines.count - remembered) }
        }
    }

    /// "1.5 (6)"
    static var appVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        return (info["CFBundleVersion"] as? String).map { "\(version) (\($0))" } ?? version
    }

    /// "14.6.1 (23G93)"
    static var macOSVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let number = "\(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
        return number + (sysctl("kern.osversion").map { " (\($0))" } ?? "")
    }

    /// "Mac16,12": the model identifier, which says the chip without saying anything about the person.
    static var macModel: String {
        sysctl("hw.model") ?? "?"
    }

    private static func sysctl(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}

/// A `Logger` that also keeps its lines in `Diagnostics.recentLines()`. It's written like one:
/// `log.error("Couldn't open \(name, privacy: .public)")`. Text and `.auto` values other than numbers are
/// private, as with `Logger`: the system log and the bug report both show "<private>" for them.
nonisolated struct AppLog: Sendable {
    private let logger: Logger
    private let category: String

    init(subsystem: String, category: String) {
        logger = Logger(subsystem: subsystem, category: category)
        self.category = category
    }

    func debug(_ message: LogMessage) { write(message, level: .debug) }
    func info(_ message: LogMessage) { write(message, level: .info) }
    func notice(_ message: LogMessage) { write(message, level: .notice) }
    func error(_ message: LogMessage) { write(message, level: .error) }
    func fault(_ message: LogMessage) { write(message, level: .fault) }

    private func write(_ message: LogMessage, level: OSLogEntryLog.Level) {
        let text = message.text
        switch level {
        case .debug: logger.debug("\(text, privacy: .public)")
        case .info: logger.info("\(text, privacy: .public)")
        case .error: logger.error("\(text, privacy: .public)")
        case .fault: logger.fault("\(text, privacy: .public)")
        default: logger.notice("\(text, privacy: .public)")
        }
        Diagnostics.remember(.init(date: Date(), category: category, level: level, text: text))
    }
}

nonisolated enum LogPrivacy: Sendable {
    case auto, `public`, `private`
}

/// A log message, put together the way `OSLogMessage` is (`"\(value, privacy: .public)"`) but as plain text.
nonisolated struct LogMessage: ExpressibleByStringInterpolation, Sendable {
    let text: String

    init(stringLiteral value: String) { text = value }
    init(stringInterpolation: Interpolation) { text = stringInterpolation.text }

    struct Interpolation: StringInterpolationProtocol {
        var text = ""

        init(literalCapacity: Int, interpolationCount: Int) { text.reserveCapacity(literalCapacity + 16 * interpolationCount) }

        mutating func appendLiteral(_ literal: String) { text += literal }

        mutating func appendInterpolation<Value>(_ value: @autoclosure () -> Value, privacy: LogPrivacy = .auto) {
            let value = value()
            switch privacy {
            case .public: text += "\(value)"
            case .private: text += "<private>"
            case .auto: text += value is any Numeric || value is Bool ? "\(value)" : "<private>"
            }
        }
    }
}
