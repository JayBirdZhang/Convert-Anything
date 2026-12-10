import AppKit
import FinderSync
import OSLog
import Security

/// Requests from Finder's "Convert to ▸" and "Undo Conversion" menu items (the Finder Menu extension). The
/// extension sends a link (FinderMenuLink.swift), which also starts the app.
///
/// Any app or web page can open a link, and a conversion moves or deletes the original, so a link is only
/// acted on when the process that sent it is this app's own extension, checked by its code signature.
enum FinderMenuRequests {
    struct Request {
        enum Action { case convert(MenuPlan.Choice), undo }
        let files: [URL]
        let action: Action
    }

    /// Set by AppModel. Requests that arrive before it's set (the link that started the app) wait for it.
    static var handler: ((Request) -> Void)? {
        didSet {
            guard let handler else { return }
            let waiting = pending
            pending = []
            waiting.forEach(handler)
        }
    }
    private static var pending: [Request] = []
    private static let log = AppLog(subsystem: Bundle.main.bundleIdentifier ?? "ConvertAnything", category: "finder-menu")

    /// From `applicationWillFinishLaunching`, so a link that started the app isn't missed.
    static func install() {
        NSAppleEventManager.shared().setEventHandler(
            Receiver.shared, andSelector: #selector(Receiver.handle(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        DistributedNotificationCenter.default().addObserver(forName: FinderMenuLink.askUndoableNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { publish(undoable: lastUndoable, always: true) }
        }
    }

    private static var lastUndoable: [URL] = []

    /// Tells the extension which files can be undone, so it shows "Undo Conversion" on them. It's a broadcast
    /// (the sandboxed extension can't be reached any other way), so it's only the paths of converted files.
    static func publish(undoable files: [URL], always: Bool = false) {
        let paths = files.map(FinderMenuLink.key).sorted()
        // Progress ticks change what the list is worked out from, not the list: only send real changes.
        guard always || paths != lastUndoable.map(FinderMenuLink.key).sorted() else { return }
        lastUndoable = files
        guard let data = try? JSONEncoder().encode(paths), let json = String(data: data, encoding: .utf8) else { return }
        DistributedNotificationCenter.default().postNotificationName(FinderMenuLink.undoableNotification, object: json,
                                                                     userInfo: nil, deliverImmediately: true)
    }

    /// Whether Finder shows the menu. It can be switched off in System Settings.
    static var isEnabled: Bool { checkEnabled() }

    /// The same check, callable off the main thread, which is where the menu's note makes it.
    nonisolated static func checkEnabled() -> Bool {
        #if DEBUG
        switch UserDefaults.standard.string(forKey: "debugFinderMenu") {   // As CompletionFeedback's note reads it
        case "off": return false
        case "on": return true
        default: break
        }
        #endif
        return FIFinderSyncController.isExtensionEnabled
    }

    /// The menu is on by default. On the first launch from an Applications folder, the extension is registered and
    /// switched on, as System Settings would do it. Only once, so switching it off there sticks. Not from a disk
    /// image or Downloads, where Finder would be pointed at a copy that's about to be moved.
    static func turnOnByDefault() {
        let key = "finderMenuTurnedOnByDefault"
        let defaults = UserDefaults.standard
        let app = Bundle.main.bundleURL.path
        let userApplications = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications").path
        guard !defaults.bool(forKey: key), app.hasPrefix("/Applications/") || app.hasPrefix(userApplications + "/"),
              let appex = Bundle.main.builtInPlugInsURL?.appending(path: "Finder Menu.appex"),
              let id = Bundle(url: appex)?.bundleIdentifier else { return }
        defaults.set(true, forKey: key)
        Task.detached(priority: .utility) {
            pluginkit(["-a", appex.path])   // Registered first: right after an update it may not be yet
            pluginkit(["-e", "use", "-i", id])
        }
    }

    private nonisolated static func pluginkit(_ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        process.arguments = arguments
        try? process.run()
        process.waitUntilExit()
    }

    /// System Settings' list of Finder extensions, where the menu is turned on and off.
    static func openSettings() { FIFinderSyncController.showExtensionManagementInterface() }

    fileprivate static func received(_ event: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let link = URLComponents(string: text), link.scheme == FinderMenuLink.scheme,
              link.host == FinderMenuLink.convertHost || link.host == FinderMenuLink.undoHost else { return }
        guard sentByOwnExtension(event) else {
            let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value ?? -1
            log.error("Ignored a convert link that didn't come from the Finder menu (sender pid \(pid))")
            return
        }
        let items = link.queryItems ?? []
        let files = items.filter { $0.name == "file" }.compactMap(\.value).map { URL(fileURLWithPath: $0) }
        let action: Request.Action
        if link.host == FinderMenuLink.undoHost {
            action = .undo
        } else if let choice = items.first(where: { $0.name == "to" })?.value.flatMap(MenuPlan.Choice.init(value:)) {
            action = .convert(choice)
        } else {
            log.error("Ignored a convert link without a format")
            return
        }
        guard !files.isEmpty else { return }
        let request = Request(files: files, action: action)
        if let handler { handler(request) } else { pending.append(request) }
    }

    /// The sender is identified by its audit token (unlike a process ID, it can't be reused by another
    /// process), and must be validly signed code at this app's own PlugIns/Finder Menu.appex.
    private static func sentByOwnExtension(_ event: NSAppleEventDescriptor) -> Bool {
        let attributes: [CFString: Any]
        if let token = event.attributeDescriptor(forKeyword: AEKeyword(keySenderAuditTokenAttr))?.data, !token.isEmpty {
            attributes = [kSecGuestAttributeAudit: token]
        } else if let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value, pid > 0 {
            attributes = [kSecGuestAttributePid: pid]
        } else {
            return false
        }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return false }
        var staticCode: SecStaticCode?
        var path: CFURL?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyPath(staticCode, [], &path) == errSecSuccess, let path = path as URL? else { return false }
        guard let plugIns = Bundle.main.builtInPlugInsURL else { return false }
        let expected = plugIns.appending(path: "Finder Menu.appex").resolvingSymlinksInPath().standardizedFileURL.path
        return path.resolvingSymlinksInPath().standardizedFileURL.path == expected
    }

    final class Receiver: NSObject {
        static let shared = Receiver()
        @objc func handle(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
            FinderMenuRequests.received(event)
        }
    }
}
