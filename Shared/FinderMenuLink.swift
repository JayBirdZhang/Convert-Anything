import Foundation

/// How the app and its Finder extension talk. The extension is sandboxed and has no shared storage with the
/// app, so requests go one way as links (which also start the app) and the list of files that can be undone
/// comes back as a broadcast the extension listens for.
enum FinderMenuLink {
    static let scheme = "convertanything"
    static let convertHost = "convert"   // convertanything://convert?to=docx&file=/path&file=/path (to=combine too)
    static let undoHost = "undo"         // convertanything://undo?file=/path

    /// App → extension: the files whose conversion can be undone. The object is a JSON array of paths.
    nonisolated static let undoableNotification = Notification.Name("io.github.jaybirdzhang.ConvertAnything.undoable")
    /// Extension → app, when the extension starts: send the list again.
    nonisolated static let askUndoableNotification = Notification.Name("io.github.jaybirdzhang.ConvertAnything.askUndoable")

    /// The form a file's path is compared in, the same on both sides.
    nonisolated static func key(_ url: URL) -> String { url.standardizedFileURL.path }
}
