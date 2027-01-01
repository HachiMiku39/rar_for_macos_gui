import SwiftUI
import AppKit
import UniformTypeIdentifiers
#if canImport(ArchiveCore)
import ArchiveCore
#endif

@MainActor final class Model: ObservableObject {
    weak var hostWindow: NSWindow?
    enum FinderDestination { case here, namedFolder }
    @Published var finderDestination: FinderDestination?
    func receiveFinderArchives(_ urls: [URL], destination: FinderDestination) {
        guard !busy, let first = urls.first else { return }
        let parent = first.deletingLastPathComponent().standardizedFileURL
        guard urls.allSatisfy({ $0.isFileURL && ArchiveVolumes.recognizes($0) &&
            $0.deletingLastPathComponent().standardizedFileURL == parent &&
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }) else { error = language.text("Select archive files in the same folder."); return }
        queue = ArchiveVolumes.sets(urls).map { BatchArchive(volumes: $0) }
        finderDestination = destination
        showQueue = true
    }
    let language = AppLanguage.shared
    @Published var archive: URL?
    @Published var entries: [ArchiveEntry] = [] { didSet { invalidatePreviewListing(); refreshVisible() } }
    @Published var selection: Set<String> = [] { didSet { if selection != oldValue { updateSelectionSize() } } }
    @Published private(set) var selectionSize: UInt64?
    @Published private(set) var preparingRows = false
    @Published var sortOrder = [ArchiveSort(.path)] { didSet { if oldValue != sortOrder { selection = []; refreshVisible() } } }
    private var summary = ArchiveSummary()
    private var sizeTask: Task<Void, Never>?
    @Published private(set) var backPaths: [String] = []
    @Published private(set) var forwardPaths: [String] = []
    private var navigating = false
    @Published var zipEncoding: ZIPNameEncoding = .auto { didSet { if oldValue != zipEncoding { invalidatePreviewListing() } } }
    @Published var detectedZIPEncoding: ZIPNameEncoding?
    @Published var quickLookURL: URL? {
        didSet {
            if oldValue != quickLookURL, let root = quickLookRoot {
                quickLookRoot = nil
                do { try FileManager.default.removeItem(at: root) }
                catch { openedCopies.append(root) } // Retry at quit if the panel is still releasing the file.
            }
        }
    }
    private var quickLookRoot: URL?
    private var previewListing: PreviewListing?
    private var previewItem: ArchiveEntry?
    let filePreview = PreviewSession()
    private lazy var previewWindow = FilePreviewWindowController(model: self)
    @Published var showQueue = false
    @Published var showChecksums = false
    @Published var queue: [BatchArchive] = []
    @Published var queueRunning = false
    @Published private(set) var batchCounts = BatchCounts()
    private var queueIndices: [UUID: Int] = [:]
    private var activeJob: UUID?
    @Published private(set) var lastBatchFailure: String?
    private var conflictForAll: ConflictChoice?
    private var conflictAlert: NSAlert?
    @Published var filter = "" { didSet { if !navigating && oldValue != filter { selection = []; refreshVisible() } } }
    @Published var busy = false { didSet { if busy != oldValue { busy ? startMonitoring() : stopMonitoring() } } }
    @Published var status = AppLanguage.shared.text("Open an archive, or drop files to create one")
    @Published var stdout = ""
    @Published var stderr = ""
    @Published var progress: Double? {
        didSet { updateEstimate(progress) }
    }
    @Published var engineTask: ArchiveTaskSnapshot?
    @Published var resourceSample = ResourceSample()
    @Published var taskPhase = "Preparing"
    @Published var currentTaskFile = ""
    @Published var hasTaskReport = false
    @Published var taskTitle = "Task progress"
    @Published var taskResult = "running"
    @Published var cancellingTask = false
    @Published private(set) var pausedTask = false
    @Published private(set) var estimatedPhaseSeconds: Int?
    private var estimate = PhaseEstimate()
    var canPauseTask: Bool {
        guard busy, hasTaskReport, !cancellingTask, let engineTask, engineTask.state == .running else { return false }
        return runner.canPause(engineTask.id)
    }
    func toggleTaskPause(for id: UUID) {
        guard engineTask?.id == id, canPauseTask, runner.setPaused(!pausedTask, for: id) else { return }
        pausedTask.toggle()
        resetEstimate()
    }
    private func resetEstimate() {
        estimate = PhaseEstimate()
        if estimatedPhaseSeconds != nil { estimatedPhaseSeconds = nil }
    }
    private func updateEstimate(_ fraction: Double?) {
        guard busy, !pausedTask, !cancellingTask else { resetEstimate(); return }
        let remaining = estimate.update(fraction, phase: taskPhase, at: ProcessInfo.processInfo.systemUptime)
        if remaining != estimatedPhaseSeconds { estimatedPhaseSeconds = remaining }
    }
    @Published var lastPhaseProgress: Double?
    @Published var taskElapsed: TimeInterval = 0
    private var taskStartedAt = ProcessInfo.processInfo.systemUptime
    private var taskHadError = false
    private lazy var progressWindow = TaskProgressWindowController(model: self)
    private var monitorTask: Task<Void, Never>?
    private var monitorID = UUID()
    private var monitorLocation: URL?
    @Published var memoryMode = MemoryMode(rawValue: UserDefaults.standard.string(forKey: "memoryMode") ?? "adaptive") ?? .adaptive {
        didSet { UserDefaults.standard.set(memoryMode.rawValue, forKey: "memoryMode"); ArchiveResources.shared.configure(memoryMode) }
    }
    @Published var password = ""
    @Published var showCreate = false
    @Published var showExtraction = false
    @Published var extractionPolicy: ExtractionPolicy = .ask
    @Published var extractionNewFolder = UserDefaults.standard.bool(forKey: "extractionNewFolder") {
        didSet { UserDefaults.standard.set(extractionNewFolder, forKey: "extractionNewFolder") }
    }
    @Published var extractionUseStaging = UserDefaults.standard.object(forKey: "extractionUseStaging") as? Bool ?? false {
        didSet { UserDefaults.standard.set(extractionUseStaging, forKey: "extractionUseStaging") }
    }
    @Published var extractionOpenFolder = true
    @Published var editRefusal = "Open an archive first."
    struct RARCommentDraft: Identifiable {
        let id = UUID()
        let archive: URL
        let text: String
    }
    @Published var rarCommentDraft: RARCommentDraft?
    private var pendingRARComment: (archive: URL, text: String)?
    private var extractionSelection: [String] = []
    var canEdit: Bool { archive != nil && editRefusal.isEmpty && !busy && !inspecting }
    @Published var inputs: [URL] = []
    @Published var error: String? { didSet { if busy && error != nil { taskHadError = true } } }
    // Share only in-memory history. Archive sessions, passwords, previews,
    // selections, progress and helper process groups stay window-local.
    private static var sessionHistory = RecentArchiveHistory()
    static let recentChanged = Notification.Name("ArchiveDesk.sessionHistoryChanged")
    private var recentHistory: RecentArchiveHistory {
        get { Self.sessionHistory }
        set {
            Self.sessionHistory = newValue
            NotificationCenter.default.post(name: Self.recentChanged, object: nil)
        }
    }
    var recent: [URL] { recentHistory.urls }
    func syncWindowPreferences(includePaths: Bool) {
        let defaults = UserDefaults.standard
        let mode = MemoryMode(rawValue: defaults.string(forKey: "memoryMode") ?? "") ?? .adaptive
        let look = defaults.string(forKey: "appearance") ?? "system"
        let theme = defaults.string(forKey: "colorTheme") == "miku" ? "miku" : "standard"
        let subfolder = defaults.bool(forKey: "extractionNewFolder")
        let staging = defaults.bool(forKey: "extractionUseStaging")
        if appearance != look { appearance = look }
        if colorTheme != theme { colorTheme = theme }
        if memoryMode != mode { memoryMode = mode }
        if extractionNewFolder != subfolder { extractionNewFolder = subfolder }
        if extractionUseStaging != staging { extractionUseStaging = staging }
        guard includePaths else { return }
        let rarPath = defaults.string(forKey: "rar") ?? "/opt/homebrew/bin/rar"
        let sevenPath = defaults.string(forKey: "sevenZipOverrideV2") ?? ""
        if rar != rarPath { rar = rarPath }
        if sevenZip != sevenPath { sevenZip = sevenPath }
    }
    private static var detachedCopies: [URL] = []
    static func cleanDetachedCopies() {
        for url in detachedCopies { try? FileManager.default.removeItem(at: url) }
        detachedCopies.removeAll()
    }
    func endWindowSession(terminating: Bool = false) {
        cancelInspection(); cancelCurrentTask()
        visibleTask?.cancel(); sizeTask?.cancel()
        if terminating {
            cleanOpenedCopies()
        } else {
            closePreview()
            // External applications may still use these until ArchiveDesk quits.
            Self.detachedCopies.append(contentsOf: openedCopies)
            openedCopies.removeAll()
        }
        hideTaskProgress()
        // Release any hosted SwiftUI panels that retain this model.
        progressWindow = TaskProgressWindowController(model: self)
        previewWindow = FilePreviewWindowController(model: self)
        hostWindow = nil
    }
    @Published private(set) var directory = ""
    @Published var packageKind: PackageKind?
    @Published var packageReport: PackageReport?
    @Published var inspecting = false
    @Published var showPackage = false
    @Published var inspectionLog = ""
    private var inspectionTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var copyRequestID: UUID?
    private let inspectionRunner = CLIRunner()
    private var inspectionID = UUID()
    @Published var appearance = UserDefaults.standard.string(forKey: "appearance") ?? "system" {
        didSet { UserDefaults.standard.set(appearance, forKey: "appearance") }
    }
    var colorScheme: ColorScheme? { appearance == "light" ? .light : appearance == "dark" ? .dark : nil }
    @Published var colorTheme = UserDefaults.standard.string(forKey: "colorTheme") == "miku" ? "miku" : "standard" {
        didSet { UserDefaults.standard.set(colorTheme, forKey: "colorTheme") }
    }
    var usesMikuTheme: Bool { colorTheme == "miku" }
    private var openedCopies: [URL] = []
    @Published var rar = UserDefaults.standard.string(forKey: "rar") ?? "/opt/homebrew/bin/rar"
    @Published var sevenZip = UserDefaults.standard.string(forKey: "sevenZipOverrideV2") ?? ""
    private var sessionID = UUID()
    private var session: ArchiveSession? { didSet { invalidatePreviewListing() } }
    var bundledSevenZip: String { Bundle.main.resourceURL?.appendingPathComponent("Tools/7zz").path ?? "" }
    var resolvedSevenZip: String { sevenZip.isEmpty ? bundledSevenZip : sevenZip }
    let runner = CLIRunner()
    init() {
        ArchiveResources.shared.configure(memoryMode)
    }
    private nonisolated func updateTask(_ id: UUID, _ apply: @escaping @MainActor (Model) -> Void) {
        Task { @MainActor in
            guard busy, monitorID == id else { return }
            apply(self)
        }
    }
    private func taskLog(stdoutLimit: Int? = 100_000) -> (String, String) -> Void {
        let id = monitorID
        return { stdout, stderr in
            self.updateTask(id) { model in
                model.stdout = stdoutLimit.map { String(stdout.suffix($0)) } ?? stdout
                model.stderr = stdoutLimit == nil ? stderr : String(stderr.suffix(100_000))
            }
        }
    }
    private func startMonitoring() {
        monitorTask?.cancel(); monitorID = UUID()
        progressWindow.hide()
        hasTaskReport = false; cancellingTask = false; taskHadError = false; taskResult = "running"; lastPhaseProgress = nil
        pausedTask = false; resetEstimate(); lastBatchFailure = nil; batchCounts = BatchCounts()
        taskStartedAt = ProcessInfo.processInfo.systemUptime; taskElapsed = 0
        let id = monitorID, engine = runner, location = monitorLocation ?? FileManager.default.temporaryDirectory
        runner.observe = { [weak self] snapshot in
            self?.updateTask(id) { model in
                if model.engineTask?.id != snapshot.id || snapshot.state != .running {
                    model.pausedTask = false
                    model.resetEstimate()
                }
                model.engineTask = snapshot
                if snapshot.state == .queued || snapshot.state == .running {
                    if !model.currentTaskFile.isEmpty { model.currentTaskFile = "" }
                    let phase = ["a": "Compressing", "x": "Extracting", "t": "Verifying", "l": "Reading archive", "lt": "Reading archive", "-cf": "Creating TAR"][snapshot.operation] ?? "Processing"
                    if model.taskPhase != phase { model.taskPhase = phase }
                    if model.progress != snapshot.fraction { model.progress = snapshot.fraction }
                } else if snapshot.state != .completed, let fraction = snapshot.fraction {
                    model.progress = fraction
                }
            }
        }
        resourceSample = ResourceSample(); engineTask = nil; progress = nil; taskPhase = "Preparing"; currentTaskFile = ""
        monitorTask = Task.detached(priority: .utility) { [weak self] in
            var sampler = ResourceSampler()
            let start = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                var counters = engine.resourceCounters()
                if let app = ResourceCounters.readProcess(getpid()) { counters["ArchiveDesk"] = app }
                let now = ProcessInfo.processInfo.systemUptime
                var sample = sampler.sample(counters, at: now); sample.elapsed = now - start
                if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: location.path) {
                    sample.capacity = (attrs[.systemSize] as? NSNumber)?.uint64Value
                    sample.free = (attrs[.systemFreeSize] as? NSNumber)?.uint64Value
                }
                await self?.acceptSample(sample, id: id)
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { break }
            }
        }
    }
    private func acceptSample(_ sample: ResourceSample, id: UUID) {
        guard busy, monitorID == id else { return }
        resourceSample = sample
        if estimate.isStale(at: ProcessInfo.processInfo.systemUptime) { resetEstimate() }
    }
    private func stopMonitoring() {
        taskElapsed = ProcessInfo.processInfo.systemUptime - taskStartedAt
        taskResult = taskHadError ? "failed" : (cancellingTask || batchCounts.cancelled > 0) ? "cancelled" : "completed"
        // Only the outer task can confirm success, after any validation and publication.
        lastPhaseProgress = taskResult == "completed" ? 1 : progress
        pausedTask = false; resetEstimate()
        monitorTask?.cancel(); monitorTask = nil; monitorID = UUID(); monitorLocation = nil
        runner.observe = nil
        // Keep the final report visible, even if the archive finished between samples.
        if hasTaskReport { progressWindow.refreshTitle() }
    }
    private func presentTaskProgress(_ title: String) {
        taskTitle = title; hasTaskReport = true; progressWindow.show()
    }
    func showTaskProgress() { if hasTaskReport { progressWindow.show() } }
    func hideTaskProgress() { progressWindow.hide() }
    @Published private(set) var visible: [ArchiveEntry] = []
    @Published private(set) var visibleTotal = 0
    private var allVisible: [ArchiveEntry] = []
    private var visibleID = UUID()
    private var visibleTask: Task<Void, Never>?
    private func refreshVisible() {
        visibleTask?.cancel()
        let id = UUID(); visibleID = id
        let source = entries, path = directory, query = filter, sort = sortOrder.first ?? ArchiveSort(.path)
        visible = []; allVisible = []; visibleTotal = 0
        preparingRows = !source.isEmpty
        guard !source.isEmpty else { return }
        visibleTask = Task {
            if !query.isEmpty {
                do { try await Task.sleep(nanoseconds: 140_000_000) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) {
                ArchiveBrowser.children(source, directory: path, filter: query, sort: sort)
            }
            let rows = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled, visibleID == id else { return }
            allVisible = rows; visibleTotal = rows.count; visible = Array(rows.prefix(2000))
            preparingRows = false
        }
    }
    func showMoreRows() { visible.append(contentsOf: allVisible.dropFirst(visible.count).prefix(2000)) }
    var selectedEntry: ArchiveEntry? { selection.count == 1 ? visible.first { selection.contains($0.id) } : nil }
    private func updateSelectionSize() {
        sizeTask?.cancel()
        selectionSize = nil
        guard !selection.isEmpty else { return }
        if let item = selectedEntry, !item.isDirectory { selectionSize = UInt64(item.size); return }
        let chosen = selection, source = entries
        sizeTask = Task {
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .utility) { ArchiveSummary.selectedBytes(chosen, in: source) }
            let bytes = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            if !Task.isCancelled { selectionSize = bytes }
        }
    }
    private func move(to path: String) {
        navigating = true
        directory = path; selection = []; filter = ""
        navigating = false
        refreshVisible()
    }
    func navigate(_ path: String) {
        if directory != path {
            backPaths.append(directory)
            if backPaths.count > 100 { backPaths.removeFirst() }
            forwardPaths.removeAll()
        }
        move(to: path)
    }
    func goBack() {
        guard !busy, let path = backPaths.popLast() else { return }
        forwardPaths.append(directory); move(to: path)
    }
    func goForward() {
        guard !busy, let path = forwardPaths.popLast() else { return }
        backPaths.append(directory); move(to: path)
    }
    func goUp() { navigate((directory as NSString).deletingLastPathComponent) }
    func clearRecent() {
        recentHistory.clear()
        UserDefaults.standard.removeObject(forKey: "recentArchives")
        NSDocumentController.shared.clearRecentDocuments(nil)
        status = language.text("History cleared. Original files were not deleted.")
    }
    private func invalidatePreviewListing() {
        sessionID = UUID()
        previewListing = nil
        if quickLookURL != nil || previewItem != nil { closePreview() }
    }
    func cleanOpenedCopies() {
        closePreview()
        for url in openedCopies { try? FileManager.default.removeItem(at: url) }
        openedCopies = []
    }
    func activate(_ item: ArchiveEntry) {
        guard !busy else { return }
        if item.isDirectory { navigate(item.path); return }
        guard item.canOpenCopy else { error = language.text("This type cannot be opened directly. Extract it first and inspect it yourself."); return }
        closePreview()
        let notice = NSAlert(); notice.messageText = language.text("Open a temporary copy?")
        notice.informativeText = language.text("The system default app will open this copy. Open only trusted files. Edits are not saved back to the archive; temporary copies are removed when ArchiveDesk quits.")
        notice.addButton(withTitle: language.text("Open")); notice.addButton(withTitle: language.text("Cancel"))
        guard notice.runModal() == .alertFirstButtonReturn else { return }
        prepareCopy(item, inspect: true) { result in
            if case .success(let url) = result { NSWorkspace.shared.open(url) }
        }
    }
    func savePaths() { for (key, value) in [("rar", rar), ("sevenZipOverrideV2", sevenZip)] { UserDefaults.standard.set(value, forKey: key) } }
    func preview(_ item: ArchiveEntry) {
        guard !busy else { return }
        if item.isDirectory { navigate(item.path); return }
        guard let kind = item.previewKind else { quickLook(item); return }
        closePreview()
        previewItem = item
        let id = filePreview.begin(name: item.name, kind: kind)
        previewWindow.show()
        guard let size = UInt64(item.size), size <= PreviewSafety.maximumBytes,
              kind != .image || size <= FilePreviewContent.imageLimit else {
            filePreview.fail(kind == .image ? "Image preview is limited to 32 MiB and 32 million pixels." : "Preview is limited to 512 MiB. Extract the file to open it.", requestID: id)
            return
        }
        prepareCopy(item, inspect: true, requestID: id, retainUntilQuit: false) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let url): self.filePreview.load(url, ownedRoot: url.deletingLastPathComponent(), requestID: id)
            case .failure(let error):
                if error is CancellationError {
                    if self.filePreview.requestID == id { self.closePreview() }
                } else { self.filePreview.fail(self.language.message(error), requestID: id) }
            }
        }
    }
    func closePreview() {
        if let id = filePreview.requestID, copyRequestID == id { cancelCurrentTask() }
        if quickLookURL != nil { quickLookURL = nil }
        previewItem = nil
        filePreview.close(); previewWindow.hide()
    }
    func extractPreviewItem() {
        guard !busy, let item = previewItem else { return }
        closePreview()
        // The main window selection might have changed while the preview was open.
        selection = [item.id]
        extract(selected: true)
    }
    func activateInBrowser(_ item: ArchiveEntry) {
        if item.previewKind != nil { preview(item) } else { activate(item) }
    }
    func quickLook(_ item: ArchiveEntry) {
        guard item.canOpenCopy else { error = language.text("This type cannot be previewed. Extract it to inspect it yourself."); return }
        guard !busy else { return }
        closePreview()
        if let size = UInt64(item.size), size > PreviewSafety.maximumBytes {
            let alert = NSAlert()
            alert.messageText = language.text("Preview is limited to 512 MiB. Extract the file to open it.")
            alert.addButton(withTitle: language.text("Extract This File…"))
            alert.addButton(withTitle: language.text("Cancel"))
            if alert.runModal() == .alertFirstButtonReturn { selection = [item.id]; extract(selected: true) }
            return
        }
        prepareCopy(item, inspect: true, retainUntilQuit: false) { result in
            switch result {
            case .success(let url):
                self.quickLookURL = url
                self.quickLookRoot = url.deletingLastPathComponent()
            case .failure(let error):
                if !(error is CancellationError) { self.error = self.language.message(error) }
            }
        }
    }
    private func prepareCopy(_ item: ArchiveEntry, inspect: Bool, requestID: UUID = UUID(), retainUntilQuit: Bool = true,
                             folder: SingleFileExporter.Folder? = nil, completion: @escaping (Result<URL, Error>) -> Void) {
        guard !busy, let source = session?.workingURL ?? archive else { completion(.failure(ArchiveError.invalid("Another task is running."))); return }
        let listing = previewListing ?? PreviewListing(entries: entries, source: source)
        previewListing = listing
        let generation = sessionID, engine = resolvedSevenZip, encoding = zipEncoding, engineRunner = runner
        var secret = password
        busy = true; copyRequestID = requestID; status = language.text("Preparing file export")
        let log = taskLog(stdoutLimit: nil)
        exportTask = Task {
            defer { copyRequestID = nil; busy = false; progress = nil }
            while !Task.isCancelled {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArchiveDesk-open-" + UUID().uuidString)
                do {
                    try Task.checkCancellation()
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    let attemptSecret = secret
                    let work = Task.detached(priority: .userInitiated) {
                        if let folder {
                            return try await folder.export(listing: listing, root: root, engine: engine, password: attemptSecret, encoding: encoding, runner: engineRunner, update: log)
                        }
                        let file = try await SingleFileExporter.export(item, listing: listing, root: root, engine: engine, password: attemptSecret, encoding: encoding, runner: engineRunner, update: log)
                        if inspect { try PreviewSafety.validate(file, inside: root) }
                        return file
                    }
                    let file = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
                    try Task.checkCancellation()
                    guard generation == sessionID else { throw CancellationError() }
                    if retainUntilQuit { openedCopies.append(root) }
                    password = attemptSecret
                    status = language.text("Temporary copy ready. Changes are not saved to the archive."); completion(.success(file))
                    return
                } catch {
                    try? FileManager.default.removeItem(at: root)
                    if let failure = error as? FileExportPasswordError, !Task.isCancelled, generation == sessionID {
                        password = ""
                        guard let replacement = requestExportPassword(item, retry: failure == .incorrect), !Task.isCancelled else {
                            status = language.text("cancelled"); completion(.failure(CancellationError())); return
                        }
                        secret = replacement
                        continue
                    }
                    if retainUntilQuit && !(error is CancellationError) { self.error = language.message(error) }
                    if error is CancellationError { status = language.text("cancelled") }
                    completion(.failure(error))
                    return
                }
            }
            completion(.failure(CancellationError()))
        }
    }
    private func requestExportPassword(_ item: ArchiveEntry, retry: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = language.text(retry ? "Incorrect password. Try again." : "Password required")
        let explanation = language.text("Enter the password to preview “{0}”. It stays in memory for this archive only.", item.name)
        alert.informativeText = explanation
        alert.addButton(withTitle: language.text("Unlock and Preview"))
        alert.addButton(withTitle: language.text("Cancel"))
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = language.text("Password")
        field.setAccessibilityLabel(language.text("Password"))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        while alert.runModal() == .alertFirstButtonReturn {
            let value = field.stringValue
            guard !value.isEmpty else { continue }
            do { _ = try ArchiveCommands.passwordSwitch(value); return value }
            catch { alert.informativeText = explanation + "\n\n" + language.message(error) }
        }
        return nil
    }
    func dragProvider(_ item: ArchiveEntry) -> NSItemProvider {
        let provider = NSItemProvider()
        guard !busy, !item.isLink, session != nil else { return provider }
        let sourceSessionID = sessionID
        let folder: SingleFileExporter.Folder?
        if selection.count > 1, selection.contains(item.id) {
            let filename = archive?.deletingPathExtension().lastPathComponent ?? ""
            let name = filename.isEmpty || filename.hasPrefix(".") ? "ArchiveDesk" : filename
            folder = .init(selected: selection, base: directory, name: name)
        } else if item.isDirectory {
            folder = .init(selected: [item.path], base: item.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")), name: item.name)
        } else { folder = nil }
        provider.suggestedName = folder?.name ?? item.name
        let type: UTType = folder != nil ? .folder : (UTType(filenameExtension: item.suffix) ?? .data)
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { completion in
            let progress = Progress(totalUnitCount: 1)
            let requestID = UUID()
            progress.cancellationHandler = { Task { @MainActor in if self.copyRequestID == requestID { self.cancelCurrentTask() } } }
            Task { @MainActor in
                guard !progress.isCancelled, self.sessionID == sourceSessionID else {
                    completion(nil, false, CancellationError()); return
                }
                self.prepareCopy(item, inspect: false, requestID: requestID, folder: folder) { result in
                    switch result {
                    case .success(let url): progress.completedUnitCount = 1; completion(url, false, nil)
                    case .failure(let error): completion(nil, false, error)
                    }
                }
            }
            return progress
        }
        return provider
    }
    func chooseBatch() {
        guard !busy else { showQueue = queueRunning; return }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        receiveArchives(panel.urls, batch: true)
    }
    func startBatch(secret: String, encoding: ZIPNameEncoding, failedOnly: Bool = false) {
        guard !busy, !queue.isEmpty, !failedOnly || queue.contains(where: { $0.state == "failed" }) else { return }
        let finder = finderDestination
        let parent: URL
        if finder != nil {
            parent = queue[0].source.deletingLastPathComponent()
        } else {
            let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
            panel.prompt = language.text("Choose Extraction Location")
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            parent = chosen
        }
        let jobs = BatchArchives.prepare(&queue, failedOnly: failedOnly)
        queueIndices = Dictionary(uniqueKeysWithValues: queue.enumerated().map { ($0.element.id, $0.offset) })
        let engine = resolvedSevenZip, policy = finder == nil ? extractionPolicy : .skip
        let engineRunner = runner, useStaging = finder != nil || extractionUseStaging
        monitorLocation = parent; busy = true; queueRunning = true
        batchCounts = BatchCounts(total: jobs.count)
        let id = monitorID
        presentTaskProgress("Batch extraction queue")
        exportTask = Task {
            defer {
                busy = false; queueRunning = false; progress = nil
                activeJob = nil; queueIndices.removeAll()
            }
            let work = Task.detached(priority: .userInitiated) {
                let diagnostic = BatchDiagnostic()
                _ = await BatchArchives.execute(jobs, process: { job in
                    diagnostic.capture("")
                    let log = await self.jobLog(for: job.id, monitor: id, diagnostic: diagnostic)
                    return try await BatchExtractor.extract(job.source, parent: parent, engine: engine, runner: engineRunner, password: secret, encoding: encoding, policy: policy, conflict: { path in await self.askConflict(path) }, update: log, progress: { report in
                        self.updateTask(id) { model in
                            guard model.activeJob == job.id else { return }
                            model.updateTaskPhase(useStaging ? "Publishing files" : "Extracting", fraction: report.fraction)
                            model.currentTaskFile = report.currentFile
                        }
                    }, useStaging: useStaging, extractHere: finder == .here)
                }, diagnostics: { diagnostic.text }, update: { job in await self.acceptJob(job) })
            }
            await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            status = language.text("Batch finished. Check each task result.")
        }
    }
    private func jobLog(for job: UUID, monitor: UUID, diagnostic: BatchDiagnostic) -> (String, String) -> Void {
        { stdout, stderr in
            diagnostic.capture(stderr)
            self.updateTask(monitor) { model in
                guard model.activeJob == job else { return }
                model.stdout = String(stdout.suffix(100_000))
                model.stderr = String(stderr.suffix(100_000))
            }
        }
    }
    private func acceptJob(_ job: BatchArchive) {
        guard let index = queueIndices[job.id], queue.indices.contains(index), queue[index].id == job.id else { return }
        queue[index] = job
        if job.state == "running" {
            activeJob = job.id; conflictForAll = nil; stderr = ""; stdout = ""
            status = job.source.lastPathComponent; progress = nil; currentTaskFile = ""; taskPhase = "Preparing"
            return
        }
        activeJob = nil
        batchCounts.record(job.state)
        if job.state == "failed" {
            taskHadError = true
            if lastBatchFailure == nil {
                lastBatchFailure = [job.source.lastPathComponent, job.archiveError.map { language.message($0) } ?? language.text(job.detail), job.diagnostics]
                    .filter { !$0.isEmpty }.joined(separator: "\n")
            }
        }
    }
    func executable(for url: URL) -> String { resolvedSevenZip }
    func chooseArchive() {
        guard !busy else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { receiveArchives([url]) }
    }
    func receive(_ urls: [URL]) {
        guard !busy, !urls.isEmpty else { return }
        if urls.allSatisfy({ ArchiveVolumes.recognizes($0) && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true }) {
            receiveArchives(urls)
        } else { inputs = urls; showCreate = true }
    }
    private func receiveArchives(_ urls: [URL], batch: Bool = false) {
        do {
            let sources = ArchiveVolumes.sets(urls)
            if !batch, sources.count == 1, let set = sources.first { open(try set.validate()) }
            else { finderDestination = nil; queue = sources.map { BatchArchive(volumes: $0) }; showQueue = true }
        } catch { self.error = language.message(error) }
    }
    func chooseInputs() {
        guard !busy else { return }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = true
        if panel.runModal() == .OK { inputs = panel.urls; showCreate = true }
    }
    func open(_ url: URL) {
        guard !busy else { return }
        cancelInspection(); packageKind = nil; packageReport = nil
        session = nil; archive = url; entries = []; selection = []; password = ""; filter = ""; directory = ""; zipEncoding = .auto; detectedZIPEncoding = nil
        recentHistory.record(url)
        browse()
    }
    func browse() {
        guard !busy, let archive else { return }
        closePreview()
        cancelInspection(); packageKind = nil; packageReport = nil
        editRefusal = "Archive must be listed successfully before editing."
        summary = ArchiveSummary()
        entries = []; selection = []; directory = ""; backPaths = []; forwardPaths = []
        detectedZIPEncoding = nil; session = nil; busy = true
        stdout = ""; stderr = ""; status = language.text("Reading archive")
        let secret = password, executable = resolvedSevenZip, encoding = zipEncoding
        let engine = runner, log = taskLog(stdoutLimit: 200_000)
        exportTask = Task {
            defer { busy = false; progress = nil }
            do {
                let work = Task.detached(priority: .userInitiated) {
                    let session = try await ArchiveSession.prepare(archive, sevenZip: executable, runner: engine, update: log)
                    let resolved = encoding.resolved(for: session.workingURL)
                    let args = try ArchiveCommands.list(session.workingURL, password: secret, using: .sevenZip, encoding: resolved)
                    let result = try await engine.run(executable: executable, arguments: args, password: secret, update: log)
                    if result.cancelled { throw CancellationError() }
                    guard result.status == 0 else {
                        throw ArchiveError.details("Engine exit code {0}. Check stderr/stdout. If the password is wrong, enter it and reload.", [String(result.status)])
                    }
                    let rows = result.archiveEntries(backend: .sevenZip)
                    let summary = try ArchiveSummary(rows)
                    let kind = PackageInspector.kind(archive: archive, entries: rows)
                    var refusal = secret.isEmpty ? (ArchiveEditor.refusal(archive, listing: result.stdout) ?? "") : "Encrypted archives are read-only in this version."
                    if encoding != .auto || resolved != .auto { refusal = "Archives using a filename encoding override are read-only." }
                    if kind == .ipa || kind == .apk { refusal = "Application packages are read-only." }
                    try Task.checkCancellation()
                    return (session, resolved, rows, summary, kind, refusal, String(result.stdout.suffix(200_000)), String(result.stderr.suffix(100_000)))
                }
                let result = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
                try Task.checkCancellation()
                session = result.0
                detectedZIPEncoding = encoding == .auto && result.1 != .auto ? result.1 : nil
                summary = result.3; editRefusal = result.5
                let kind = result.4
                packageKind = kind == .ipa || kind == .apk || ["ipa", "apk"].contains(archive.pathExtension.lowercased()) ? kind : nil
                stdout = result.6; stderr = result.7
                entries = result.2
                status = language.text("{0} items · {1}", String(entries.count), archive.lastPathComponent)
            } catch is CancellationError {
                cancellingTask = true; status = language.text("cancelled")
            } catch {
                if Task.isCancelled { cancellingTask = true; status = language.text("cancelled") }
                else { self.error = language.message(error); status = language.text("Reading the archive failed. Check the task log.") }
            }
        }
    }
    func cancelInspection() {
        inspectionTask?.cancel(); inspectionTask = nil
        inspectionID = UUID(); inspecting = false
    }
    func cancelCurrentTask() {
        if busy { cancellingTask = true }
        exportTask?.cancel()
        if let alert = conflictAlert { alert.window.sheetParent?.endSheet(alert.window, returnCode: .abort) }
    }
    func inspectPackage() {
        showPackage = true
        guard !inspecting, !busy, let archive, packageKind != nil else { return }
        packageReport = nil; inspectionLog = ""; inspecting = true
        let id = UUID(); inspectionID = id
        let engine = resolvedSevenZip, secret = password, engineRunner = inspectionRunner
        let rulesURL = Bundle.main.resourceURL?.appendingPathComponent("PackageRules/apk-packers.json")
        let rules = rulesURL.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([PackerRule].self, from: $0) } ?? []
        inspectionTask = Task {
            let work = Task.detached(priority: .utility) {
                try await PackageInspector.inspect(archive: archive, sevenZip: engine, password: secret, runner: engineRunner, rules: rules) { a, b in
                    Task { @MainActor in if self.inspectionID == id { self.inspectionLog = String((a + "\n" + b).suffix(100_000)) } }
                }
            }
            do {
                let report = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
                if inspectionID == id { packageReport = report }
            } catch {
                if inspectionID == id {
                    packageReport = PackageReport(kind: packageKind ?? .other, warnings: [error.localizedDescription])
                }
            }
            if inspectionID == id { inspecting = false }
        }
    }
    func extract(selected: Bool) {
        guard !busy else { return }
        guard archive != nil, !entries.isEmpty else { return }
        guard summary.canExtract else { error = language.text("This archive contains unsafe paths or links. Extraction was refused; inspect it with a trusted tool."); return }
        guard !selected || !selection.isEmpty else { return }
        // Preserve directory selections instead of expanding thousands of paths into argv.
        extractionSelection = selected ? Array(selection).sorted() : []; showExtraction = true
    }
    func performExtraction() {
        guard !busy, let archive else { return }
        conflictForAll = nil
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.prompt = language.text("Choose Extraction Location")
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let destination = extractionNewFolder ? parent.appendingPathComponent(archive.deletingPathExtension().lastPathComponent + "-" + String(UUID().uuidString.prefix(8)), isDirectory: true) : parent
        do {
            try ExtractionMerger.checkDirectory(parent)
            let useStaging = extractionUseStaging
            let stage = useStaging ? try ExtractionStaging.create(in: parent) : destination
            if extractionNewFolder {
                do { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false) }
                catch { if useStaging { try? FileManager.default.removeItem(at: stage) }; throw error }
            }
            monitorLocation = destination
            showExtraction = false; busy = true; stdout = ""; stderr = ""; status = language.text("Extracting to {0}", destination.lastPathComponent)
            presentTaskProgress("Extracting")
            let source = session?.workingURL ?? archive, chosen = extractionSelection, secret = password, engine = resolvedSevenZip, engineRunner = runner
            let policy = extractionPolicy, openFolder = extractionOpenFolder, encoding = zipEncoding
            let mobile = (packageKind == .ipa || packageKind == .apk) && useStaging
            let log = taskLog(), id = monitorID
            exportTask = Task {
                defer { busy = false; progress = nil; if useStaging { try? FileManager.default.removeItem(at: stage) } }
                do {
                    let work = Task.detached(priority: .userInitiated) {
                        if mobile {
                            _ = try await PackageExporter.extract(archive: source, destination: stage, selected: chosen, sevenZip: engine, password: secret, runner: engineRunner, update: log)
                        } else {
                            // Keep multi-volume siblings available to the ordinary engine.
                            let listed = try await engineRunner.run(executable: engine, arguments: ArchiveCommands.list(source, password: secret, using: .sevenZip, encoding: encoding), password: secret, update: log)
                            if listed.cancelled { throw CancellationError() }
                            guard listed.status == 0 else { throw ArchiveError.invalid("Reading the archive failed. Check the task log.") }
                            let rows = listed.archiveEntries(backend: .sevenZip)
                            let compressed = UInt64((try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                            if !useStaging {
                                return try await DirectExtractor.extract(source, entries: rows, compressedBytes: compressed, destination: destination, selected: chosen, engine: engine, password: secret, encoding: encoding, runner: engineRunner, update: log, conflict: { path in await self.askConflict(path) })
                            }
                            try await ExtractionStaging.extract(source, entries: rows, compressedBytes: compressed, stage: stage, destination: destination, selected: chosen, engine: engine, password: secret, encoding: encoding, runner: engineRunner, update: log)
                        }
                        await self.updateTaskPhase("Publishing files", fraction: nil)
                        return try await ExtractionMerger.merge(from: stage, to: destination, policy: policy, conflict: { path in
                            await self.askConflict(path)
                        }) { report in self.updateTask(id) { model in
                            model.status = model.extractionSummary(report)
                            model.updateTaskPhase("Publishing files", fraction: report.fraction)
                            model.currentTaskFile = report.currentFile
                        } }
                    }
                    let report = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
                    status = extractionSummary(report)
                    if openFolder { NSWorkspace.shared.open(destination) }
                } catch is CancellationError {
                    cancellingTask = true; status = language.text("Cancelled. Completed files may remain in the destination.")
                } catch { self.error = language.message(error); status = language.text("Export incomplete. Partial files may remain in the destination.") }
            }
        } catch { self.error = language.message(error) }
    }
    private func extractionSummary(_ report: ExtractionReport) -> String {
        language.text("Written: {0} · Skipped: {1} · Renamed: {2} · Backups: {3}", String(report.written), String(report.skipped), String(report.renamed), String(report.backups))
    }
    private func updateTaskPhase(_ phase: String, fraction: Double?) { guard busy else { return }; taskPhase = phase; progress = fraction }
    private func askConflict(_ path: String) async -> ConflictChoice {
        if let conflictForAll { return conflictForAll }
        if Task.isCancelled { return .cancel }
        let alert = NSAlert(); alert.messageText = language.text("File already exists")
        alert.showsSuppressionButton = true; alert.suppressionButton?.title = language.text("Apply to all conflicts in this archive")
        conflictAlert = alert
        let restoreProgress = progressWindow.isVisible
        progressWindow.hide() // Do not cover a conflict sheet with the progress panel.
        alert.informativeText = path + "\n" + language.text("Replacing keeps a backup beside the existing file.")
        for title in ["Do not replace", "Replace this file", "Replace all", "Cancel Task"] { alert.addButton(withTitle: language.text(title)) }
        guard let window = self.hostWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else { return .cancel }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window.attachedSheet ?? window) { response in
                self.conflictAlert = nil
                if restoreProgress { self.progressWindow.show() }
                let choice: ConflictChoice
                switch response {
                case .alertFirstButtonReturn: choice = .skip
                case .alertSecondButtonReturn: choice = .replace
                case .alertThirdButtonReturn: choice = .replaceAll; self.conflictForAll = .replace
                default: choice = .cancel
                }
                if alert.suppressionButton?.state == .on { self.conflictForAll = choice }
                continuation.resume(returning: choice)
            }
        }
    }
    func addToArchive() {
        guard canEdit else { return }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = true
        guard panel.runModal() == .OK else { return }
        editArchive(.add(panel.urls), detail: language.text("Selected files are added at the archive root. Matching paths will be replaced."))
    }
    func deleteFromArchive() {
        guard canEdit, !selection.isEmpty else { return }
        editArchive(.delete(Array(selection)), detail: language.text("Delete selected items and their contents from this archive?") + "\n" + selection.sorted().joined(separator: "\n"))
    }
    func renameInArchive() {
        guard canEdit, let item = selectedEntry, !item.isDirectory else { return }
        let alert = NSAlert(); alert.messageText = language.text("Rename in Archive")
        let input = NSTextField(string: item.name); input.frame = NSRect(x: 0, y: 0, width: 340, height: 24); alert.accessoryView = input
        alert.addButton(withTitle: language.text("Continue")); alert.addButton(withTitle: language.text("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { _ = try ArchiveEditor.renameDestination(item.path, name: input.stringValue, entries: entries) }
        catch { self.error = language.message(error); return }
        editArchive(.rename(item.path, input.stringValue), detail: item.path + " → " + input.stringValue)
    }
    private func editArchive(_ edit: ArchiveEdit, detail: String) {
        guard canEdit, let archive else { return }
        if archive.pathExtension.lowercased() == "rar" && !requireRAR() { return }
        let alert = NSAlert(); alert.messageText = language.text("Modify this archive?")
        alert.informativeText = detail + "\n\n" + language.text("A copy is modified and tested first. The original is kept as an ArchiveDesk-backup file before replacement. This needs extra disk space.")
        alert.addButton(withTitle: language.text("Continue")); alert.addButton(withTitle: language.text("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        cancelInspection(); busy = true; stdout = ""; stderr = ""; status = language.text("Editing archive copy")
        let engine = resolvedSevenZip, rarEngine = rar, engineRunner = runner
        let log = taskLog()
        exportTask = Task {
            do {
                let work = Task.detached(priority: .userInitiated) {
                    try await ArchiveEditor.apply(edit, archive: archive, sevenZip: engine, rar: rarEngine, runner: engineRunner, update: log)
                }
                let backup = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
                busy = false; browse()
                let done = NSAlert(); done.messageText = language.text("Archive updated")
                done.informativeText = language.text("Original backup: {0}", backup.path); done.addButton(withTitle: language.text("OK"))
                if let window = self.hostWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) { done.beginSheetModal(for: window) { _ in } }
            } catch { self.error = language.message(error); status = language.text("Editing stopped. The original archive was not replaced."); busy = false }
        }
    }
    func test() {
        guard !busy else { return }
        guard let archive else { return }
        do { launch(language.text("Testing archive"), executable: executable(for: archive), args: try ArchiveCommands.test(session?.workingURL ?? archive, password: password, using: .sevenZip), secret: password) } catch { self.error = language.message(error) }
    }
    func openRARComment() {
        guard canEdit, let archive, ArchiveCommands.backend(archive) == .rar, requireRAR() else { return }
        let executable = rar, engine = runner
        busy = true; stdout = ""; stderr = ""; status = language.text("Reading RAR comment")
        let log = taskLog()
        exportTask = Task {
            defer { busy = false; progress = nil }
            do {
                let text = try await RARUtilities.comment(archive, executable: executable, runner: engine, update: log)
                try Task.checkCancellation()
                guard self.archive == archive else { return }
                rarCommentDraft = RARCommentDraft(archive: archive, text: text)
                status = language.text("{0} items · {1}", String(entries.count), archive.lastPathComponent)
            } catch is CancellationError {
                cancellingTask = true; status = language.text("cancelled")
            } catch {
                self.error = language.message(error); status = language.text("Cannot read this RAR comment.")
            }
        }
    }

    func saveRARComment(_ text: String, draft: RARCommentDraft) {
        guard rarCommentDraft?.id == draft.id, draft.archive == archive, canEdit else { return }
        pendingRARComment = (draft.archive, text)
        rarCommentDraft = nil
    }

    // Present the normal edit confirmation only after the comment sheet has closed.
    func finishRARComment() {
        guard let pending = pendingRARComment else { return }
        pendingRARComment = nil
        guard archive == pending.archive, canEdit else { return }
        editArchive(.comment(pending.text), detail: language.text(pending.text.isEmpty ? "Remove the RAR comment?" : "Save this RAR comment?"))
    }

    func repairRAR() {
        // A damaged archive may not have listed successfully. Repair only needs the source URL.
        guard !busy, let archive, ArchiveCommands.backend(archive) == .rar, requireRAR() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.title = language.text("Repair RAR Archive")
        panel.prompt = language.text("Repair")
        panel.message = language.text("Choose where to save a tested copy of {0}. The original stays unchanged. Some files may not be recoverable.", archive.lastPathComponent)
        panel.directoryURL = archive.deletingLastPathComponent()
        guard panel.runModal() == .OK, let destination = panel.url, !busy, self.archive == archive else { return }
        monitorLocation = destination
        busy = true; stdout = ""; stderr = ""; status = language.text("Repairing RAR archive")
        presentTaskProgress("Repairing RAR archive")
        let log = taskLog(), engine = runner, executable = rar, secret = password
        exportTask = Task {
            defer { busy = false; progress = nil }
            do {
                let repaired = try await RARUtilities.repair(archive, into: destination, executable: executable,
                                                            password: secret, runner: engine, update: log)
                status = language.text("Repaired copy saved as {0}", repaired.lastPathComponent)
                NSWorkspace.shared.activateFileViewerSelecting([repaired])
            } catch is CancellationError {
                cancellingTask = true; status = language.text("cancelled")
            } catch {
                self.error = language.message(error)
                status = language.text("Repair failed. The original archive was not changed.")
            }
        }
    }
    func recovery(_ command: String) {
        guard !busy else { return }
        guard requireRAR() else { return }
        guard let archive, ArchiveCommands.backend(archive) == .rar else { return }
        let alert = NSAlert(); alert.messageText = command.hasPrefix("rr") ? language.text("Add a 3% recovery record to the original archive?") : language.text("Create 10% recovery volumes beside the archive?")
        alert.informativeText = language.text("Recovery records modify the original RAR. Recovery volumes require a multi-volume RAR. Keep a backup."); alert.addButton(withTitle: language.text("Continue")); alert.addButton(withTitle: language.text("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { launch(language.text("Recovery Data"), executable: rar, args: [command, "-cfg-", try ArchiveCommands.passwordSwitch(password), "--", archive.path], secret: password) } catch { self.error = language.message(error) }
    }
    func create(password secret: String, headers: Bool, volume: Int, recovery: Int, options: CreationOptions) {
        guard !busy else { return }
        if options.format == .rar && !requireRAR() { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Archive." + options.format.rawValue; panel.title = language.text("Create Archive")
        guard panel.runModal() == .OK, let selectedOutput = panel.url else { return }
        do {
            _ = try ArchiveCommands.create(output: selectedOutput, inputs: inputs, password: secret, headers: headers, volumeMB: volume, recovery: recovery, options: options)
            let engine = options.format == .rar ? rar : resolvedSevenZip, source = inputs, engineRunner = runner
            monitorLocation = selectedOutput.deletingLastPathComponent()
            showCreate = false; busy = true; stdout = ""; stderr = ""; status = language.text("Create Archive")
            let log = taskLog(), id = monitorID
            presentTaskProgress("Create Archive")
            exportTask = Task {
                defer { busy = false; progress = nil }
                do {
                    let work = Task.detached(priority: .userInitiated) {
                        try await ArchiveCreator.create(output: selectedOutput, inputs: source, password: secret, headers: headers, volumeMB: volume, recovery: recovery, options: options, executable: engine, runner: engineRunner, phase: { phase, fraction in
                            self.updateTask(id) { $0.updateTaskPhase(phase, fraction: fraction) }
                        }, update: log)
                    }
                    let output = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
                    status = language.text("{0} · Done", language.text("Create Archive"))
                    NSWorkspace.shared.activateFileViewerSelecting([output])
                } catch is CancellationError { cancellingTask = true; status = language.text("Cancelled. No unfinished archive was published.") }
                catch { self.error = language.message(error); status = language.text("Creation failed. No unfinished archive was published.") }
            }
        } catch { self.error = language.message(error) }
    }
    var totalUncompressedBytes: UInt64 { summary.bytes }
    func archiveInfo() {
        guard let archive else { return }
        let bytes = totalUncompressedBytes
        let formatted = ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
        let alert = NSAlert()
        alert.messageText = language.text("Archive Information")
        alert.informativeText = archive.lastPathComponent + "\n" +
            language.text("Files: {0} · Folders: {1}", String(summary.files), String(entries.count - summary.files)) + "\n" +
            language.text("Uncompressed Size: {0} bytes", "\(formatted) · \(bytes)") + "\n" +
            language.text("Based on the loaded listing, not a complete format-property inspection.")
        alert.addButton(withTitle: language.text("OK")); alert.runModal()
    }
    func check(_ path: String) { savePaths(); launch(language.text("Checking engine"), executable: path, args: ["-?"]) }
    private func requireRAR() -> Bool {
        guard !FileManager.default.isExecutableFile(atPath: rar) else { return true }
        let alert = NSAlert()
        alert.messageText = language.text("RAR Tool Required")
        alert.informativeText = language.text("RAR creation and recovery require the RARLAB tool. Download it from the official website, unpack it, and select rar in Settings.")
        alert.addButton(withTitle: language.text("Open Download Page")); alert.addButton(withTitle: language.text("Cancel"))
        if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(URL(string: "https://www.rarlab.com/download.htm")!) }
        return false
    }
    func launch(_ title: String, executable: String, args: [String], secret: String = "") {
        guard !busy else { return }
        busy = true; progress = nil; stdout = ""; stderr = ""; status = title
        let log = taskLog(stdoutLimit: 200_000)
        if args.first != "-?" { presentTaskProgress(title) }
        exportTask = Task {
            defer { busy = false; progress = nil }
            do {
                let result = try await runner.run(executable: executable, arguments: args, password: secret, update: log)
                stdout = String(result.stdout.suffix(200_000)); stderr = String(result.stderr.suffix(100_000))
                if result.cancelled { cancellingTask = true; status = language.text("Cancelled. Partial output may remain; check the destination.") }
                else if result.status == 0 { status = language.text("{0} · Done", title) }
                else { status = language.text("{0} · Exit code {1}", title, String(result.status)); error = language.text("Engine exit code {0}. Check stderr/stdout. If the password is wrong, enter it and reload.", String(result.status)) }
            } catch is CancellationError {
                cancellingTask = true; status = language.text("cancelled")
            } catch { self.error = language.message(error); status = language.text("Unable to Run") }
        }
    }
}
