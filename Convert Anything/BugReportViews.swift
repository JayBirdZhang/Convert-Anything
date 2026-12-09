import AppKit
import SwiftUI

extension BugReport {
    nonisolated enum Destination: Sendable { case form, issue }

    static let help = "Opens a form in your browser with versions and a recent log filled in. "
        + "File names and paths are left out; you see it all before sending."
    static let jobHelp = "Opens a form in your browser with this conversion's formats and error filled in. "
        + "File names and paths are left out; you see it all before sending."

    /// The report being prepared, so pressing again while it's on its way doesn't open a second tab.
    private static var preparing: Task<Void, Never>?

    /// Gathers the details and opens the pre-filled page in the browser. Reading the log takes
    /// a second or more, so it happens off the main thread; await the task to know when it's done.
    @discardableResult
    static func open(_ destination: Destination, model: AppModel, for job: Job? = nil) -> Task<Void, Never> {
        if let preparing { return preparing }
        var report = BugReport()
        var redactor = Redactor()
        // Every file and folder name the app knows, so names with spaces go too, not only their last word.
        let urls = model.jobs.flatMap { [$0.originalURL, $0.fileURL, $0.resultURL].compactMap { $0 } }
        redactor.names = urls.flatMap {
            [$0.lastPathComponent, $0.deletingPathExtension().lastPathComponent, $0.deletingLastPathComponent().lastPathComponent]
        } + model.watchedFolders.map { URL(fileURLWithPath: $0).lastPathComponent }
        if let job {
            report.conversion = "\(shownExtension(job.originalURL)) → \(shownExtension(job.fileURL))"
            if case .failed(let message) = job.state {
                report.errorMessage = String(redactor(message).prefix(maxErrorLength))
            }
        }
        let task = Task {
            let url = await Task.detached(priority: .userInitiated) { [report, redactor] in
                var report = report
                report.log = recentLog(redactor: redactor)
                return destination == .form ? report.formURL : report.issueURL
            }.value
            NSWorkspace.shared.open(url)
            preparing = nil
        }
        preparing = task
        return task
    }

    /// The extension as typed, if it looks like one.
    private static func shownExtension(_ url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        return !ext.isEmpty && ext.count <= 10 && ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) ? ext : "?"
    }
}

/// Settings' Help card: two equal ways to report a bug, a form or a GitHub issue, side by side.
struct BugReportCard: View {
    let model: AppModel
    /// The one being prepared. If that takes a moment, its button says so.
    @State private var preparing: BugReport.Destination?

    var body: some View {
        Card(title: "Help") {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    SettingTitle("Report a bug")
                    Text("Opens in your browser with the details filled in. File names are left out.")
                        .font(.system(size: 10.5))   // As SettingRow's second line
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    button("Use a Form…", for: .form, help: BugReport.help)
                    button("Use GitHub…", for: .issue,
                           help: "Opens a public GitHub issue with the same details filled in. Needs a GitHub account.")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .disabled(preparing != nil)
        }
    }

    private func button(_ title: String, for destination: BugReport.Destination, help: String) -> some View {
        Button { report(destination) } label: {
            // Both texts are always there, one hidden, so the button doesn't change size.
            ZStack {
                controlText(title).opacity(preparing == destination ? 0 : 1)
                controlText("Preparing…").foregroundStyle(.secondary).opacity(preparing == destination ? 1 : 0)
            }
            .frame(maxWidth: .infinity)
        }
        .help(help)
    }

    private func report(_ destination: BugReport.Destination) {
        preparing = destination
        Task {
            await BugReport.open(destination, model: model).value
            preparing = nil
        }
    }
}
