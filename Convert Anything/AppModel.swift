import AppKit
import Observation
import OSLog
import PDFKit
import ServiceManagement
import UserNotifications

@Observable final class Job: Identifiable {
    enum State: Equatable {
        case waiting
        case converting(progress: Double?)
        case done
        case failed(String)
        case cancelled
        case undone
    }

    let id = UUID()
    let originalURL: URL    // Where the file was before the rename, e.g. notes.md
    let fileURL: URL        // The renamed file, which ends up holding the converted result, e.g. notes.docx
    let from: Format
    let to: Format
    let started = Date()
    var state: State = .waiting
    var originalInTrash: URL?
    var keptAt: Date?       // With "Keep privately", when the original was put away
    var originalGone = false    // Kept privately, then deleted: Undo is greyed out
    var keptOriginal: URL?  // With "Keep both", where the original was put back
    var resultURL: URL?     // The converted file, or a folder of images when every page was exported
    var combinedInto: URL?  // When the batch's PDFs were merged, the merged file (the separate ones are in the Trash)
    var resultMissing = false   // Showing it in Finder found it gone
    var pageCount: Int?
    var task: Task<Void, Never>?
    var alreadyPDF = false  // A PDF picked for "Combine into One PDF": nothing to convert, it's merged as it is

    init(originalURL: URL, fileURL: URL, from: Format, to: Format) {
        self.originalURL = originalURL
        self.fileURL = fileURL
        self.from = from
        self.to = to
    }

    var isActive: Bool {
        switch state {
        case .waiting, .converting: true
        default: false
        }
    }

    var canUndo: Bool { originalInTrash != nil || keptOriginal != nil }
}

/// Renames that arrive together for the same folder and target format, such as a Finder batch rename.
/// A single rename is a batch of one.
@Observable final class Batch: Identifiable {
    let id = UUID()
    let folder: URL
    let to: Format
    var jobs: [Job] = []
    var lastAdded = Date()
    var summarized = false      // Its notification has been sent; later renames start a new batch
    var reported = false        // The menu-bar icon has shown its result (this comes with the notification, or just after a join)
    var combineFailed = false   // Merging its files into one went wrong
    var combinedURL: URL?       // When a batch renamed to PDF or M4B was merged into one file
    var joinProgress: Double?   // While an audiobook's parts are being joined into one, how far along it is
    var joinTask: Task<Void, Error>?
    var combine: Bool?          // Set only for Finder-menu batches: whether to merge, whatever the settings say

    init(folder: URL, to: Format) {
        self.folder = folder
        self.to = to
    }

    var isActive: Bool { joinProgress != nil || jobs.contains(where: \.isActive) }
    var finishedCount: Int { jobs.count(where: { !$0.isActive }) }

    /// Converting has finished but the menu-bar icon hasn't shown the result yet: the batch is waiting for more
    /// renames, or is about to be joined. Cancelled files alone have nothing to show.
    var isSettling: Bool {
        guard !isActive, !reported else { return false }
        return jobs.contains { job in
            switch job.state {
            case .done, .failed: true
            default: false
            }
        }
    }

    /// Fraction of the batch's work that's done, counting each file's own progress.
    var progress: Double {
        if let joinProgress { return joinProgress }
        guard !jobs.isEmpty else { return 0 }
        let total = jobs.reduce(0.0) { sum, job in
            switch job.state {
            case .waiting: sum
            case .converting(let progress): sum + (progress ?? 0)
            default: sum + 1
            }
        }
        return total / Double(jobs.count)
    }
}

/// What happens to the original file after a conversion.
/// (1.5 and earlier also had "Move to Trash"; that setting now means `backup`, which keeps the Trash clear.)
enum OriginalsMode: String, CaseIterable {
    case backup, keep, delete

    var title: String {
        switch self {
        case .backup: "Keep privately"
        case .keep: "Keep next to the new file"
        case .delete: "Delete"
        }
    }
}

@Observable final class AppModel {
    var watchedFolders: [String] {
        didSet { defaults.set(watchedFolders, forKey: Keys.watchedFolders); restartWatcher() }
    }
    var isWatching: Bool {
        didSet { defaults.set(!isWatching, forKey: Keys.paused); restartWatcher() }
    }
    var originals: OriginalsMode {
        didSet { defaults.set(originals.rawValue, forKey: Keys.originals) }
    }
    /// How long "Keep privately" keeps originals. A change takes effect at once, including for ones already kept.
    var keepOriginalsDays: Int {
        didSet {
            defaults.set(keepOriginalsDays, forKey: Keys.keepOriginalsDays)
            lastBackupCleanup = .distantPast
            cleanUpBackups()
        }
    }
    var quality: Quality {
        didSet { defaults.set(quality.rawValue, forKey: Keys.quality) }
    }
    var combinePDFs: Bool {
        didSet { defaults.set(combinePDFs, forKey: Keys.combinePDFs) }
    }
    var combineAudiobooks: Bool {
        didSet { defaults.set(combineAudiobooks, forKey: Keys.combineAudiobooks) }
    }
    var showNotifications: Bool {
        didSet { defaults.set(showNotifications, forKey: Keys.notifications) }
    }
    var editableSlides: Bool {
        didSet { defaults.set(editableSlides, forKey: Keys.editableSlides) }
    }
    var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    /// Newest first.
    private(set) var batches: [Batch] = []

    var jobs: [Job] { batches.flatMap(\.jobs) }
    var hasActiveJobs: Bool { batches.contains(where: \.isActive) }
    /// Nothing is converting, but a batch is still waiting to show its result. The menu-bar ring stays full
    /// until then, so it turns into the checkmark together with the notification.
    var isSettling: Bool { batches.contains(where: \.isSettling) }

    /// Drives the breathing dot in the menu-bar icon. Only ticks while something is converting.
    private(set) var pulsePhase: Double = 0
    private var pulseTask: Task<Void, Never>?

    /// The checkmark in the menu-bar icon and the notifications-off note.
    let feedback = CompletionFeedback()

    /// Overall progress for the menu-bar ring: a single file's own progress (nil when it doesn't report any),
    /// or, with several files on the go, how much of all of them is done.
    var activeProgress: Double? {
        let running = batches.filter(\.isActive)
        let jobs = running.flatMap(\.jobs)
        if jobs.count == 1 {
            if case .converting(let progress) = jobs[0].state { return progress }
            return nil
        }
        guard !jobs.isEmpty else { return nil }
        return running.reduce(0.0) { $0 + $1.progress * Double($1.jobs.count) } / Double(jobs.count)
    }

    /// How long after a rename another one still joins the same batch.
    private static let batchWindow: TimeInterval = 2

    private let defaults = UserDefaults.standard
    private let watcher = FolderWatcher()
    // Video and Keynote/Numbers/Pages jobs run one at a time; everything else a few at a time, so a big batch
    // doesn't start dozens of converters at once.
    private let heavyLane = Lane(limit: 1)
    private let lightLane = Lane(limit: max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
    private let log = AppLog(subsystem: Bundle.main.bundleIdentifier ?? "ConvertAnything", category: "conversion")
    private var askedForNotifications = false
    private let notificationDelegate = NotificationDelegate()
    private let undoStore = UndoStore()
    /// Jobs whose undo is waiting for Finder to notice the rename (see `undo`).
    private var undoing: Set<ObjectIdentifier> = []
    private var lastBackupCleanup = Date.distantPast

    private enum Keys {
        static let watchedFolders = "watchedFolders"
        static let paused = "paused"
        static let trashOriginals = "moveOriginalsToTrash"   // Older setting, replaced by `originals`
        static let originals = "originals"
        static let keepOriginalsDays = "keepOriginalsDays"
        static let quality = "quality"
        static let combinePDFs = "combinePDFs"
        static let combineAudiobooks = "combineAudiobooks"
        static let notifications = "showNotifications"
        static let editableSlides = "editableSlides"
    }

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaultFolders = ["Desktop", "Documents", "Downloads"].map { home.appending(path: $0).path }
        watchedFolders = defaults.stringArray(forKey: Keys.watchedFolders) ?? defaultFolders
        isWatching = !defaults.bool(forKey: Keys.paused)
        let oldTrashSetting = defaults.object(forKey: Keys.trashOriginals) as? Bool
        originals = defaults.string(forKey: Keys.originals).flatMap(OriginalsMode.init) ?? (oldTrashSetting == false ? .delete : .backup)
        let days = defaults.integer(forKey: Keys.keepOriginalsDays)
        keepOriginalsDays = OriginalsBackup.durations.contains(days) ? days : 3
        quality = defaults.string(forKey: Keys.quality).flatMap(Quality.init) ?? .balanced
        combinePDFs = defaults.object(forKey: Keys.combinePDFs) as? Bool ?? true
        combineAudiobooks = defaults.object(forKey: Keys.combineAudiobooks) as? Bool ?? true
        showNotifications = defaults.object(forKey: Keys.notifications) as? Bool ?? true
        editableSlides = defaults.object(forKey: Keys.editableSlides) as? Bool ?? true
        launchAtLogin = SMAppService.mainApp.status == .enabled

        UNUserNotificationCenter.current().delegate = notificationDelegate
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: Self.undoableCategory,
                                   actions: [UNNotificationAction(identifier: NotificationDelegate.undoAction, title: "Undo")],
                                   intentIdentifiers: []),
        ])
        notificationDelegate.onUndo = { [weak self] id in
            guard let self, let batch = batches.first(where: { $0.id == id }) else { return }
            undoAll(batch)
        }
        watcher.onRename = { [weak self] from, to in self?.handleRename(from: from, to: to) }
        Updates.isBusy = { [weak self] in self?.hasActiveJobs ?? false }   // An update's restart waits for these
        FinderMenuRequests.handler = { [weak self] request in self?.handle(request) }
        FinderMenuRequests.publish(undoable: [], always: true)   // A Finder menu still holding a list from before the app restarted
        watchUndoable()
        IWork.needsAttention = { [weak self] title, body in
            Task { @MainActor [weak self] in self?.notify(title, body: body, important: true) }
        }
        BackgroundLaunch.shared.whenNormal { [weak self] in
            self?.restartWatcher()
            self?.cleanUpBackups()
        }
    }

    private func restartWatcher() {
        watcher.watch(isWatching && !BackgroundLaunch.shared.isHolding ? watchedFolders : [])
    }

    // MARK: Deciding whether a rename is a conversion request

    private func handleRename(from oldURL: URL, to newURL: URL) {
        if let record = undoStore.records.first(where: { $0.converted == oldURL.path && $0.original == newURL.path }),
           OriginalsBackup.isGone(URL(fileURLWithPath: record.trashed), keepFor: keepOriginalsFor) {
            // The kept original has expired: say so, then convert back as usual.
            undoStore.remove(converted: record.converted)
            originalGone(newURL.lastPathComponent)
        }
        // Renaming a converted file back to its old name (also what ⌘Z in Finder does) restores the original.
        if let record = undoStore.match(converted: oldURL.path, original: newURL.path) {
            restoreOriginal(record, at: newURL)
            return
        }

        let name = newURL.lastPathComponent
        guard !name.hasPrefix("."), !name.hasPrefix("~$"),
              let oldFormat = Format(fileExtension: oldURL.pathExtension) else { return }
        guard let newFormat = Format(fileExtension: newURL.pathExtension) else {
            noteUnknownExtension(from: oldURL, to: newURL, oldFormat: oldFormat)
            return
        }
        guard oldFormat != newFormat else { return }   // Includes harmless renames like .jpg → .jpeg

        // A text file renamed to .json is only fixing its extension when it really holds JSON.
        if newFormat == .json && oldFormat == .txt && Sniffer.looksLikeJSON(newURL) { return }
        guard let source = sourceFormat(of: newURL, oldFormat: oldFormat) else { return }
        // Already in the new format: the rename just fixed a wrong extension. (An audiobook is an M4A file too.)
        guard source != newFormat, !(source == .m4b && newFormat == .m4a) else { return }

        let job = Job(originalURL: oldURL, fileURL: newURL, from: source, to: newFormat)
        let folder = newURL.deletingLastPathComponent()
        let batch: Batch
        if let open = batches.first(where: {
            $0.folder == folder && $0.to == newFormat && !$0.summarized && $0.combine == nil
                && Date().timeIntervalSince($0.lastAdded) < Self.batchWindow
        }) {
            batch = open
        } else {
            batch = newBatch(folder: folder, to: newFormat)
        }
        start(job, in: batch)
    }

    private func newBatch(folder: URL, to format: Format) -> Batch {
        let batch = Batch(folder: folder, to: format)
        batches.insert(batch, at: 0)
        trimHistory()
        return batch
    }

    /// Adds a renamed file to a batch and converts it, or puts its name back when it can't become that format.
    private func start(_ job: Job, in batch: Batch) {
        batch.jobs.append(job)
        batch.lastAdded = Date()
        let source = job.from, newFormat = job.to

        guard Converter.route(from: source, to: newFormat) != nil else {
            revertRename(job)
            job.state = .failed(failureMessage(ConversionError.unsupported(source, newFormat), for: job))
            summarizeWhenFinished(batch)
            return
        }
        job.task = Task { await run(job) }
        updatePulse()
    }

    // MARK: Finder's "Convert to" menu

    /// Converts files chosen in Finder's "Convert to ▸" menu. Each one is renamed to the new extension and
    /// converted exactly as if the user had renamed it: the Originals setting, undo, Recent and notifications
    /// all work the same. It works in any folder, and while watching is paused, because it was asked for.
    ///
    /// Plain "PDF" gives one PDF per file. "Combine into One PDF" merges them into one whatever the Combine
    /// PDFs setting says, taking selected PDFs as they are; it goes in the first file's folder.
    func handle(_ request: FinderMenuRequests.Request) {
        switch request.action {
        case .convert(let choice): convert(request.files, choice: choice)
        case .undo: undo(files: request.files)
        }
    }

    private func convert(_ files: [URL], choice: MenuPlan.Choice) {
        let combine = choice == .combine
        let target: Format
        switch choice {
        case .format(let format): target = format
        case .combine: target = .pdf
        }
        let fileManager = FileManager.default
        var made: [URL: Batch] = [:]
        func batch(for file: URL) -> Batch {
            let folder = (combine ? files[0] : file).deletingLastPathComponent()
            if let batch = made[folder] { return batch }
            let batch = newBatch(folder: folder, to: target)
            batch.combine = combine
            made[folder] = batch
            return batch
        }

        for file in files {
            guard let oldFormat = Format(fileExtension: file.pathExtension), fileManager.fileExists(atPath: file.path) else { continue }
            if combine && oldFormat == .pdf {
                let job = Job(originalURL: file, fileURL: file, from: .pdf, to: .pdf)
                job.alreadyPDF = true
                job.state = .done
                job.resultURL = file
                let batch = batch(for: file)
                batch.jobs.append(job)
                batch.lastAdded = Date()
                continue
            }
            guard oldFormat != target else { continue }
            let renamed = uniqueFileURL(file.deletingPathExtension().appendingPathExtension(target.preferredExtension))
            do {
                // The folder watcher ignores the app's own renames, so this doesn't start a second conversion.
                try fileManager.moveItem(at: file, to: renamed)
            } catch {
                log.error("Finder menu couldn't rename \(file.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                notify("Couldn't convert \(file.lastPathComponent)", body: error.localizedDescription)
                continue
            }
            guard let source = sourceFormat(of: renamed, oldFormat: oldFormat) else {
                try? fileManager.moveItem(at: renamed, to: file)
                notify("Couldn't convert \(file.lastPathComponent)", body: "Convert Anything can't read this file.")
                continue
            }
            // It already was the new format under a wrong extension: the rename fixed it.
            guard source != target else { continue }
            start(Job(originalURL: file, fileURL: renamed, from: source, to: target), in: batch(for: file))
        }
        for batch in made.values {
            if batch.jobs.isEmpty { batches.removeAll { $0 === batch } } else { summarizeWhenFinished(batch) }
        }
    }

    /// What's actually inside the file decides the source format, not the old extension.
    /// Nil when it's not something we understand, which is left alone.
    private func sourceFormat(of url: URL, oldFormat: Format) -> Format? {
        switch Sniffer.detect(url, claimed: oldFormat) {
        case .format(let detected): detected
        case .text: oldFormat.isPlainText ? oldFormat : .txt
        case .iWork: oldFormat.isIWork ? oldFormat : nil
        case .unknown: nil
        }
    }

    /// Extensions people add to keep a copy or mark a file, which aren't asking for a conversion.
    private static let notConversions: Set<String> = [
        "bak", "old", "orig", "tmp", "temp", "backup", "copy", "part", "crdownload", "download", "lock", "swp",
    ]
    private var unknownRenames: [(name: String, ext: String, message: String)] = []
    private var unknownFlush: Task<Void, Never>?

    /// A known kind of file renamed to an extension we don't know (.epub, .xyz): nothing is converted and the
    /// file keeps the name it was given, but the user hears why nothing happened. Only a plain extension swap
    /// on a file we can read counts, so saves that go through temporary names stay quiet. There's no history
    /// row (a row needs a target format), just a notification, and one for a whole batch rename.
    private func noteUnknownExtension(from oldURL: URL, to newURL: URL, oldFormat: Format) {
        let ext = newURL.pathExtension.lowercased()
        guard (1...6).contains(ext.count), ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              !Self.notConversions.contains(ext),
              oldURL.deletingPathExtension().lastPathComponent == newURL.deletingPathExtension().lastPathComponent,
              showNotifications,
              let source = sourceFormat(of: newURL, oldFormat: oldFormat) else { return }
        unknownRenames.append((newURL.lastPathComponent, ext, UnsupportedConversion.unknownExtension(ext, from: source)))
        guard unknownFlush == nil else { return }
        unknownFlush = Task {
            try? await Task.sleep(for: .seconds(Self.batchWindow))
            let renames = unknownRenames
            unknownRenames = []
            unknownFlush = nil
            log.notice("\(renames.count) file(s) renamed to an extension we don't know: \(renames.map(\.ext).joined(separator: ","), privacy: .public)")
            if let only = renames.first, renames.count == 1 {
                notify("Couldn't convert \(only.name)", body: only.message)
            } else {
                let extensions = renames.map(\.ext).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                notify("Couldn't convert \(renames.count) files",
                       body: "Convert Anything doesn't know " + extensions.prefix(3).map { ".\($0)" }.joined(separator: ", ") + ".")
            }
        }
    }

    /// Plain words for a failure. A rename to a format that can't be made from the file also says what would work.
    private func failureMessage(_ error: Error, for job: Job) -> String {
        if case ConversionError.unsupported(let from, let to) = error {
            return UnsupportedConversion.message(from: from, to: to, originalExtension: job.originalURL.pathExtension)
        }
        return error.localizedDescription
    }

    // MARK: Running a conversion

    private func run(_ job: Job) async {
        defer {
            updatePulse()
            if let batch = batches.first(where: { $0.jobs.contains { $0 === job } }) { summarizeWhenFinished(batch) }
        }
        let lane = Converter.isHeavy(from: job.from, to: job.to) ? heavyLane : lightLane
        await lane.acquire()
        defer { lane.release() }

        let fileManager = FileManager.default
        let workDir = fileManager.temporaryDirectory.appending(path: "ConvertAnything/\(job.id.uuidString)")
        defer { try? fileManager.removeItem(at: workDir) }

        do {
            try Task.checkCancellation()
            job.state = .converting(progress: nil)
            try fileManager.createDirectory(at: workDir, withIntermediateDirectories: true)

            // Work on a private copy (an instant clone on APFS) so the user's file is untouched until the end.
            let input = workDir.appending(path: "input.\(job.from.rawValue)")
            try fileManager.copyItem(at: job.fileURL, to: input)
            let dates = OriginalDates(of: job.fileURL)   // The result keeps them, whatever its format

            let request = Converter.Request(
                input: input, from: job.from, to: job.to, workDir: workDir,
                title: job.fileURL.deletingPathExtension().lastPathComponent,
                originalDir: job.fileURL.deletingLastPathComponent(),
                allPages: true,   // A multi-page PDF or deck renamed to an image gives every page
                outputExtension: job.fileURL.pathExtension.lowercased(),
                editableSlides: editableSlides,
                quality: quality)
            let output = try await Converter.convert(request) { progress in
                Task { @MainActor in
                    if job.isActive { job.state = .converting(progress: progress) }
                }
            }
            try Task.checkCancellation()

            guard fileManager.fileExists(atPath: job.fileURL.path) else {
                throw ConversionError.failed("The file was moved or deleted while converting.")
            }

            switch originals {
            case .backup:
                job.originalInTrash = try OriginalsBackup.keep(input, named: job.originalURL.lastPathComponent)
                job.keptAt = Date()
            case .keep:
                let keep = fileManager.fileExists(atPath: job.originalURL.path) ? uniqueFileURL(job.originalURL) : job.originalURL
                try fileManager.moveItem(at: input, to: keep)
                job.keptOriginal = keep
            case .delete:
                break
            }

            var isFolder: ObjCBool = false
            if fileManager.fileExists(atPath: output.path, isDirectory: &isFolder), isFolder.boolValue {
                // Every page became its own image: they go in a folder named after the file, which replaces it.
                // The renamed file still holds the original contents, which are already backed up.
                let folder = uniqueURL(job.fileURL.deletingPathExtension())
                try fileManager.moveItem(at: output, to: folder)
                try fileManager.removeItem(at: job.fileURL)
                job.resultURL = folder
                job.pageCount = try fileManager.contentsOfDirectory(atPath: folder.path).count
                dates.apply(to: folder)
            } else {
                // Write the new contents into the renamed file itself rather than swapping in a new file,
                // so it stays the same file to Finder (keeping its tags and Finder's ⌘Z for the rename).
                try overwrite(job.fileURL, with: output)
                dates.apply(to: job.fileURL)
                job.resultURL = job.fileURL
                if let trashed = job.originalInTrash {
                    undoStore.add(UndoRecord(converted: job.fileURL.path, original: job.originalURL.path,
                                             trashed: trashed.path, date: Date()))
                }
            }

            job.state = .done
            cleanUpBackups()
        } catch is CancellationError {
            revertRename(job)
            job.state = .cancelled
        } catch ConversionError.cancelled {
            revertRename(job)
            job.state = .cancelled
        } catch {
            log.error("\(job.from.rawValue, privacy: .public) → \(job.to.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            revertRename(job)
            job.state = .failed(failureMessage(error, for: job))
        }
    }

    private func updatePulse() {
        if hasActiveJobs, pulseTask == nil {
            pulseTask = Task {
                // About 12 frames a second, one breath every 1.6 seconds.
                while !Task.isCancelled {
                    pulsePhase += 2 * .pi / 19
                    try? await Task.sleep(for: .milliseconds(84))
                }
            }
        } else if !hasActiveJobs {
            pulseTask?.cancel()
            pulseTask = nil
            pulsePhase = 0
        }
    }

    /// Sends one notification for the whole batch once all its files are finished and no more renames
    /// are arriving for it.
    private func summarizeWhenFinished(_ batch: Batch) {
        guard !batch.isActive, !batch.summarized else { return }
        // Renames trickle in, so a batch waits a moment for more before it's summed up. Finder's menu hands
        // over all its files at once, so there's nothing to wait for.
        let window = batch.combine == nil ? Self.batchWindow : 0
        Task {
            // Until the window since the last rename has passed (a newer rename moves it on).
            while true {
                let wait = batch.lastAdded.addingTimeInterval(window).timeIntervalSinceNow
                guard wait > 0 else { break }
                try? await Task.sleep(for: .seconds(wait))
            }
            guard !batch.isActive, !batch.summarized else { return }
            batch.summarized = true
            if batch.to == .pdf ? (batch.combine ?? combinePDFs) : batch.to == .m4b && (batch.combine ?? combineAudiobooks) {
                await combine(batch)
            }
            summarize(batch)
            // The icon follows the notification (or what it would have said), so they appear together.
            let failed = batch.combineFailed || batch.jobs.contains { if case .failed = $0.state { true } else { false } }
            let done = batch.jobs.count { $0.state == .done }
            feedback.completed(failed ? .failed : done > 0 ? .succeeded : nil, actions: done)
            batch.reported = true
        }
    }

    /// Merges a batch's new PDFs (in name order) into one "Combined.pdf", or its new audiobooks into one book
    /// named after their album, a chapter each, and trashes the separate ones.
    private func combine(_ batch: Batch) async {
        let files = batch.jobs.filter { $0.state == .done }.compactMap(\.resultURL)
            .filter { $0.pathExtension.lowercased() == batch.to.rawValue }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard files.count > 1 else { return }
        var name = "Combined"
        if batch.to == .m4b, let album = await Audiobook.album(of: files) {
            name = album.replacing(/[\/:]/, with: "-").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            if name.isEmpty { name = "Combined" }
        }
        let combined = uniqueFileURL(batch.folder.appending(path: "\(name).\(batch.to.rawValue)"))
        do {
            if batch.to == .m4b {
                // Cancelling the batch now stops the join; the separate books stay.
                batch.joinProgress = 0
                updatePulse()
                defer { batch.joinProgress = nil; batch.joinTask = nil; updatePulse() }
                let quality = quality
                let task = Task {
                    try await Audiobook.combine(files, into: combined, title: name, quality: quality) { progress in
                        Task { @MainActor in if batch.joinProgress != nil { batch.joinProgress = progress } }
                    }
                }
                batch.joinTask = task
                try await task.value
            } else {
                try await Task.detached(priority: .utility) {
                    let merged = PDFDocument()
                    for url in files {
                        guard let document = PDFDocument(url: url) else { continue }
                        for index in 0..<document.pageCount {
                            if let page = document.page(at: index) { merged.insert(page, at: merged.pageCount) }
                        }
                    }
                    guard merged.write(to: combined) else { throw ConversionError.failed("Couldn't write the combined PDF.") }
                }.value
            }
            // The separate files were only steps on the way, so they're deleted. Selected PDFs that went in as they
            // were are originals, so they follow the Originals setting.
            for url in files {
                let selected = batch.jobs.first { $0.alreadyPDF && $0.fileURL == url }
                switch selected != nil ? originals : .delete {
                case .backup:
                    selected?.originalInTrash = try? OriginalsBackup.keep(url, named: url.lastPathComponent)
                case .delete: try? FileManager.default.removeItem(at: url)
                case .keep: break
                }
            }
            batch.jobs.forEach { undoStore.remove(converted: $0.fileURL.path) }
            batch.jobs.filter { $0.resultURL.map(files.contains) == true }.forEach { $0.combinedInto = combined }
            batch.combinedURL = combined
        } catch ConversionError.cancelled {
            log.notice("Joining the audiobook was cancelled")
        } catch {
            log.error("Combining \(batch.to.rawValue, privacy: .public) files failed: \(error.localizedDescription, privacy: .public)")
            batch.combineFailed = true
        }
    }

    private func summarize(_ batch: Batch) {
        let done = batch.jobs.filter { $0.state == .done }
        let failed = batch.jobs.compactMap { job -> (Job, String)? in
            if case .failed(let message) = job.state { (job, message) } else { nil }
        }
        log.notice("Batch to \(batch.to.rawValue, privacy: .public) finished: \(done.count) converted, \(failed.count) failed, \(batch.jobs.count) total")

        if batch.jobs.count == 1, let job = batch.jobs.first {
            if job.state == .done, let result = job.resultURL {
                let detail = job.pageCount.map { " · \($0) \(job.to.kind == .image ? "images" : "files")" } ?? ""
                notify("Converted \(result.lastPathComponent)", body: "\(job.from.displayName) → \(job.to.displayName)\(detail)",
                       reveal: [result], undo: batch)
            } else if let (job, message) = failed.first {
                notify("Couldn't convert \(job.originalURL.lastPathComponent)", body: message)
            }
            return
        }

        let target = batch.to.displayName
        if let combined = batch.combinedURL {
            let skipped = failed.isEmpty ? "" : " · \(failed.count) couldn't be converted"
            notify("Combined \(done.count) files into \(combined.lastPathComponent)", body: "In \(batch.folder.lastPathComponent)\(skipped)",
                   reveal: [combined], undo: batch)
        } else if failed.isEmpty {
            guard !done.isEmpty else { return }   // Everything was cancelled
            notify("Converted \(done.count) files to \(target)",
                   body: batch.combineFailed ? "They couldn't be joined into one." : "In \(batch.folder.lastPathComponent)",
                   reveal: done.compactMap(\.resultURL), undo: batch)
        } else if done.isEmpty {
            notify("Couldn't convert \(failed.count) files to \(target)", body: failed[0].1)
        } else {
            let names = failed.prefix(3).map { $0.0.originalURL.lastPathComponent }.joined(separator: ", ")
            let more = failed.count > 3 ? " and \(failed.count - 3) more" : ""
            notify("Converted \(done.count) of \(done.count + failed.count) files to \(target)",
                   body: "Not converted: \(names)\(more)", reveal: done.compactMap(\.resultURL), undo: batch)
        }
    }

    /// Puts the old name back so the file's extension matches its contents again.
    private func revertRename(_ job: Job) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: job.fileURL.path),
              !fileManager.fileExists(atPath: job.originalURL.path) else { return }
        try? fileManager.moveItem(at: job.fileURL, to: job.originalURL)
    }

    /// The converted file now has its old name again: put the original back in its place.
    private func restoreOriginal(_ record: UndoRecord, at url: URL) {
        let fileManager = FileManager.default
        do {
            try fileManager.trashItem(at: url, resultingItemURL: nil)
            try fileManager.moveItem(at: URL(fileURLWithPath: record.trashed), to: url)
            OriginalsBackup.discardFolder(of: URL(fileURLWithPath: record.trashed))
            undoStore.remove(converted: record.converted)
            jobs.first { $0.state == .done && $0.fileURL.path == record.converted }?.state = .undone
            feedback.completed(.succeeded, actions: 1)
            notify("Restored \(url.lastPathComponent)", body: "The original is back. The converted file is in the Trash.")
        } catch {
            notify("Couldn't restore \(url.lastPathComponent)", body: error.localizedDescription)
        }
    }

    // MARK: Actions from the menu

    func cancel(_ job: Job) {
        job.task?.cancel()
    }

    /// Trashes the converted file (or folder of images) and brings the original back from the Trash.
    /// Finder's "Undo Conversion": undoes the conversions whose results these are, the same as the Undo
    /// button in Recent. A combined PDF undoes its whole batch.
    func undo(files: [URL]) {
        let keys = Set(files.map(FinderMenuLink.key))
        var found = false
        for batch in batches {
            if let combined = batch.combinedURL, keys.contains(FinderMenuLink.key(combined)) {
                undoAll(batch)
                found = true
                continue
            }
            for job in batch.jobs where job.state == .done && job.canUndo && job.combinedInto == nil {
                if let result = job.resultURL, keys.contains(FinderMenuLink.key(result)) { undo(job); found = true }
            }
        }
        // The menu can be a step behind, for example when the app was quit since.
        if !found { notify("Couldn't undo", body: "Convert Anything no longer has the original of \(files[0].lastPathComponent).", important: true) }
    }

    /// Converted files (or folders of pages, or combined PDFs) whose conversion can still be undone.
    var undoableResults: [URL] {
        batches.flatMap { batch -> [URL] in
            if let combined = batch.combinedURL { return [combined] }
            return batch.jobs.filter { $0.state == .done && $0.canUndo && $0.combinedInto == nil }.compactMap(\.resultURL)
        }
    }

    /// Keeps Finder's "Undo Conversion" items in step with what can be undone.
    private func publishUndoable() {
        FinderMenuRequests.publish(undoable: undoableResults)
    }

    /// Publishes again whenever anything `undoableResults` depends on changes (a conversion finishing, an undo,
    /// the history being trimmed), so no code path has to remember to.
    private func watchUndoable() {
        withObservationTracking { _ = undoableResults } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.publishUndoable()
                self?.watchUndoable()
            }
        }
    }

    func undo(_ job: Job) {
        guard job.state == .done, job.originalInTrash != nil || job.keptOriginal != nil,
              !undoing.contains(ObjectIdentifier(job)) else { return }
        let fileManager = FileManager.default
        let result = job.resultURL ?? job.fileURL
        guard !job.originalGone else { return }
        if let kept = job.originalInTrash, OriginalsBackup.isGone(kept, keepFor: keepOriginalsFor) {
            job.originalGone = true
            undoStore.remove(converted: job.fileURL.path)
            originalGone(job.originalURL.lastPathComponent)
            return
        }
        do {
            guard let trashed = job.originalInTrash else {
                // With "Keep both" the original is already there; undoing just removes the converted file.
                if fileManager.fileExists(atPath: result.path) {
                    try fileManager.trashItem(at: result, resultingItemURL: nil)
                }
                finishUndo(job)
                return
            }
            guard !fileManager.fileExists(atPath: job.originalURL.path) else {
                throw ConversionError.failed("A file named \(job.originalURL.lastPathComponent) already exists.")
            }
            guard fileManager.fileExists(atPath: trashed.path) else {
                throw ConversionError.failed("The original can't be found anymore.")
            }
            guard fileManager.fileExists(atPath: result.path) else {
                try fileManager.moveItem(at: trashed, to: job.originalURL)
                finishUndo(job)
                return
            }
            // Do what ⌘Z in Finder does: give the converted file (or folder) the original's name first, wait for
            // Finder to notice, then swap the original in under that same name. Finder then keeps the icon where it
            // was instead of placing the original as a new file. (The watcher ignores the app's own renames.)
            try fileManager.moveItem(at: result, to: job.originalURL)
            undoing.insert(ObjectIdentifier(job))
            Task {
                // Finder needs about half a second to pick up a rename; without it the icon still jumps.
                try? await Task.sleep(for: .seconds(1))
                defer { undoing.remove(ObjectIdentifier(job)) }
                do {
                    try fileManager.trashItem(at: job.originalURL, resultingItemURL: nil)
                } catch {
                    try? fileManager.moveItem(at: job.originalURL, to: result)
                    notify("Couldn't undo", body: error.localizedDescription)
                    return
                }
                do {
                    try fileManager.moveItem(at: trashed, to: job.originalURL)
                    finishUndo(job)
                } catch {
                    let whereabouts = OriginalsBackup.contains(trashed) ? "The converted file is in the Trash; try Undo again."
                        : "Both files are in the Trash."
                    notify("Couldn't undo", body: "\(error.localizedDescription) \(whereabouts)")
                }
            }
        } catch {
            notify("Couldn't undo", body: error.localizedDescription)
        }
    }

    private func finishUndo(_ job: Job) {
        if let kept = job.originalInTrash { OriginalsBackup.discardFolder(of: kept) }
        undoStore.remove(converted: job.fileURL.path)
        job.state = .undone
        feedback.completed(.succeeded, actions: 1)
    }

    /// Shown even with notifications off, since the user asked for the original back.
    private func originalGone(_ name: String) {
        log.notice("Undo: kept original of \(name, privacy: .private) has expired")
        notify("Couldn't restore \(name)", body: "The original was kept for \(OriginalsBackup.describe(days: keepOriginalsDays)) and has since been deleted.",
               important: true)
    }

    private var keepOriginalsFor: TimeInterval { TimeInterval(keepOriginalsDays) * 24 * 60 * 60 }

    /// Until when a privately kept original can still be brought back.
    func keptUntil(_ job: Job) -> Date? {
        job.keptAt.map { $0.addingTimeInterval(keepOriginalsFor) }
    }

    /// Why Undo is greyed out: the privately kept original has been deleted. Nil when Undo can work.
    func undoUnavailableReason(_ job: Job) -> String? {
        guard job.keptAt != nil else { return nil }
        if let until = keptUntil(job), until < Date() {
            return "The original was deleted on \(until.formatted(date: .abbreviated, time: .shortened))."
        }
        return job.originalGone ? "The original has been deleted." : nil
    }

    /// Deletes originals kept longer than the chosen time: at launch, then at most once a day after a conversion.
    private func cleanUpBackups() {
        guard Date().timeIntervalSince(lastBackupCleanup) > 24 * 60 * 60 else { return }
        lastBackupCleanup = Date()
        let keepFor = keepOriginalsFor
        Task.detached(priority: .background) { OriginalsBackup.removeExpired(keepFor: keepFor) }
    }

    /// Selects the file in Finder. If it has been moved or deleted since, opens its folder and marks the row.
    func reveal(_ job: Job) {
        let url = job.combinedInto ?? (job.state == .done ? job.resultURL ?? job.fileURL : job.originalURL)
        let found = FinderReveal.show([url])
        if job.state == .done { job.resultMissing = !found }
    }

    func cancel(_ batch: Batch) {
        batch.joinTask?.cancel()
        batch.jobs.filter(\.isActive).forEach { $0.task?.cancel() }
    }

    func undoAll(_ batch: Batch) {
        let undoable = batch.jobs.filter { $0.state == .done && $0.canUndo && undoUnavailableReason($0) == nil }
        undoable.forEach(undo)
        if let combined = batch.combinedURL, FileManager.default.fileExists(atPath: combined.path) {
            try? FileManager.default.trashItem(at: combined, resultingItemURL: nil)
            batch.combinedURL = nil
            if undoable.isEmpty { feedback.completed(.succeeded, actions: 1) }   // Otherwise each file's undo reports
        }
    }

    /// Selects the converted files in Finder, or the folder if none were converted.
    func reveal(_ batch: Batch) {
        let results = batch.combinedURL.map { [$0] } ?? batch.jobs.filter { $0.state == .done }.compactMap(\.resultURL)
        FinderReveal.show(results.isEmpty ? [batch.folder] : results, in: batch.folder)
    }

    func clearFinished() {
        batches.removeAll { !$0.isActive }
    }

    #if DEBUG
    /// Fills the history with made-up conversions, for previews and UI snapshots. Pause watching first.
    func showSamples(_ samples: [Batch]) {
        samples.forEach { $0.reported = true }
        batches = samples
    }
    #endif

    func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Watch"
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        let new = panel.urls.map(\.path).filter { !watchedFolders.contains($0) }
        watchedFolders += new
    }

    func removeFolder(_ path: String) {
        watchedFolders.removeAll { $0 == path }
    }

    /// "deck", then "deck 2", "deck 3"… if that name is taken.
    private func uniqueURL(_ url: URL) -> URL {
        var candidate = url
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent().appending(path: "\(url.lastPathComponent) \(number)")
            number += 1
        }
        return candidate
    }

    /// "notes.md", then "notes 2.md", "notes 3.md"… if that name is taken.
    private func uniqueFileURL(_ url: URL) -> URL {
        let folder = url.deletingLastPathComponent(), ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var candidate = url
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appending(path: ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
        return candidate
    }

    /// Replaces a file's contents in place, in 8 MB chunks.
    private func overwrite(_ file: URL, with source: URL) throws {
        let reader = try FileHandle(forReadingFrom: source)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? reader.close(); try? writer.close() }
        try writer.truncate(atOffset: 0)
        while let chunk = try reader.read(upToCount: 8 << 20), !chunk.isEmpty {
            try writer.write(contentsOf: chunk)
        }
    }

    /// Keeps the 20 most recent finished batches (a batch counts once, however many files it has).
    private func trimHistory() {
        var finished = 0
        batches.removeAll { batch in
            guard !batch.isActive else { return false }
            finished += 1
            return finished > 20
        }
    }

    // MARK: Notifications

    private static let undoableCategory = "undoable"

    /// `important` notifications (an app is waiting for you) are shown even with "Notify when conversions finish" off.
    /// With `undo`, the notification has an Undo button for that batch, when it can be undone (not with Originals set to Delete).
    private func notify(_ title: String, body: String, reveal: [URL] = [], undo batch: Batch? = nil, important: Bool = false) {
        guard showNotifications || important else { return }
        let center = UNUserNotificationCenter.current()
        if !askedForNotifications {
            askedForNotifications = true
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if !reveal.isEmpty { content.userInfo["reveal"] = reveal.map(\.path) }
        if let batch, batch.jobs.contains(where: { $0.state == .done && $0.canUndo }) {
            content.categoryIdentifier = Self.undoableCategory
            content.userInfo["batch"] = batch.id.uuidString
        }
        let id = UUID().uuidString
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        if !important { feedback.posted(id) }   // It goes when the menu-bar icon's ✓ or ! does
    }
}

/// Shows banners even while the app's menu is open, opens the file in Finder when one is clicked, and undoes the
/// conversion from its Undo button.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let undoAction = "undo"
    var onUndo: ((UUID) -> Void)?

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if response.actionIdentifier == Self.undoAction {
            guard let id = (response.notification.request.content.userInfo["batch"] as? String).flatMap(UUID.init) else { return }
            await MainActor.run { onUndo?(id) }
            return
        }
        if let link = response.notification.request.content.userInfo["open"] as? String, let url = URL(string: link) {
            await MainActor.run { _ = NSWorkspace.shared.open(url) }   // "Updated to …": the release notes
            return
        }
        guard let paths = response.notification.request.content.userInfo["reveal"] as? [String] else { return }
        await FinderReveal.show(paths.map { URL(fileURLWithPath: $0) })
    }
}

/// Lets up to `limit` tasks through at once; the rest wait their turn in order.
final class Lane {
    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = limit
    }

    func acquire() async {
        guard running >= limit else { running += 1; return }
        await withCheckedContinuation { waiting.append($0) }   // The releasing task hands over its slot
    }

    func release() {
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
    }
}
