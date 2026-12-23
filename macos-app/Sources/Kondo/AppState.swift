import AppKit
import Foundation
import KondoCore
import Observation
import OSLog
import ServiceManagement

struct ActionItem: Identifiable, Equatable {
    let file: CatalogFile
    let action: ActionObligation
    var dismissalKey: String { "\(file.revisionKey):\(action.rawValue)" }
    var id: String { "\(file.id):\(action.rawValue)" }
}

/// Progress of the one-time automatic pass that tags the newest untagged files,
/// so the first run ends with a result in Finder instead of a status screen.
enum InitialOrganizePhase: Equatable {
    case waiting
    case running(done: Int, total: Int)
    case finished(count: Int)
}

@Observable
final class AppState {
    private nonisolated static let logger = Logger(subsystem: "com.kondo.app", category: "AppState")

    var config: KondoConfig
    var settingsPane: SettingsView.Pane = .downloads
    var isAccessibilityTrusted: Bool = false
    var hasDownloadsAccess: Bool = false
    var isModelReady: Bool = false
    var isDownloadingModel: Bool = false
    var downloadProgress: ModelDownloadProgress?
    var downloadError: String?
    var isTaggingRecent: Bool = false
    /// First-run result for the activation summary. `nil` means the one-time
    /// automatic pass doesn't apply (already ran, or onboarding isn't finished).
    private(set) var initialOrganizePhase: InitialOrganizePhase?
    /// Zero-model findings (installers, duplicates, named documents) built once
    /// during first-run setup so the model download wait demonstrates real value.
    private(set) var readyNowPreview: ReadyNowPreview?
    var statusMessage: String = "Ready"
    var lastPredictionSummary: String = "Ready for your next upload"
    var recentOperations: [OperationRecord] = []
    let search = SearchController()
    let updateManager = UpdateManager()

    let catalog: FileCatalog
    private let configStore: ConfigStore
    private let modelManager: ModelManager
    let engine: LlamaServerEngine
    let embeddingEngine: LlamaEmbeddingEngine
    private var ledger: Ledger?
    private var watcher: DownloadsWatcher?
    private var deferredFiles = Set<URL>()
    private var uploadMonitor: UploadPickerMonitor?
    private var statusPollTask: Task<Void, Never>?
    private var watcherRestart: Task<Void, Never>?
    private var lifecycleTimer: Task<Void, Never>?
    private var backgroundIndexTask: Task<Void, Never>?
    private var installRetryTask: Task<Void, Never>?
    private var installAttempts = 0
    var lifecycleTask: Task<Void, Never>?
    var lifecycleProposals: [LifecycleProposal] = []
    var lifecycleSelection = Set<String>()
    var lifecycleStatus = ""
    private var lifecycleReviewed = Set<String>()
    private var lifecycleGeneration = UUID()
    /// Deterministic exact-duplicate families, no model involved. Kept separate from
    /// `lifecycleProposals` so the Cleanup pane can show them before setup finishes.
    var duplicateGroups: [LifecycleReview.DuplicateGroup] = []
    var duplicateSelection = Set<String>()
    var duplicateStatus = ""
    private var catchUpTask: Task<Void, Never>?
    private var warmUpTask: Task<Void, Never>?
    var isArchiving = false
    var unavailableCapturePaths: [String] = []
    var actionItems: [ActionItem] = []
    private(set) var dismissedActionKeys: Set<String> = Set(
        UserDefaults.standard.stringArray(forKey: "dismissedActionItems") ?? []
    )

    static func count(_ n: Int, _ noun: String) -> String {
        "\(n) \(noun)\(n == 1 ? "" : "s")"
    }

    /// Files flagged as still requiring action (unpaid bills, unsigned contracts, open
    /// deadlines). Drives the menu-bar badge so the most time-sensitive computed fact
    /// is glanceable instead of buried in a settings pane.
    var needsActionCount: Int {
        actionItems.filter { $0.action == .needsAction }.count
    }

    func undoArchiveBatch(source: String) {
        guard let ledger, let id = UUID(uuidString: String(source.dropFirst("lifecycle:".count))) else { return }
        Task {
            do {
                let undone = try await ledger.undoArchiveBatch(id: id)
                await catalog.update(paths: undone.flatMap { [$0.sourcePath, $0.destPath] }, rescan: false)
                statusMessage = "Restored \(Self.count(undone.count, "archived file"))"
            } catch {
                statusMessage = "Batch undo stopped: \(error.localizedDescription)"
                await catalog.rebuild()
            }
            await refreshOperations()
        }
    }

    init(configStore: ConfigStore = ConfigStore()) {
        self.configStore = configStore
        let loaded = configStore.load()
        self.config = loaded
        self.embeddingEngine = LlamaEmbeddingEngine()
        self.catalog = FileCatalog(root: loaded.watchDirectoryURL,
            additionalRoots: loaded.captureDirectoryURLs.filter { $0 != loaded.watchDirectoryURL },
            cacheDirectory: KondoPaths.appSupportDirectory.appendingPathComponent("DocumentIndex"), config: loaded,
            semanticEmbedder: embeddingEngine)
        self.modelManager = ModelManager()
        self.engine = LlamaServerEngine()
        self.ledger = try? Ledger()
        self.isAccessibilityTrusted = AccessibilityTools.isTrusted()
        self.isModelReady = modelManager.isModelReady()
        self.hasDownloadsAccess = Self.checkDownloadsAccess(url: loaded.watchDirectoryURL)
    }

    func startServices() {
        search.start()
        Task {
            await refreshOperations()
            await refreshActionItems()
            scheduleBackgroundIndexing()
            prewarmEngine()
            prefetchVisionAdapter()
            prefetchEmbeddingModel()
            scheduleCatchUpTagging()
        }

        if uploadMonitor == nil {
            let monitor = UploadPickerMonitor(
                catalog: catalog,
                configProvider: { [weak self] in self?.config ?? KondoConfig() },
                engineProvider: { [weak self] in self?.isModelReady == true ? self?.engine : nil }
            )
            monitor.onPrediction = { [weak self] pred in
                if !pred.displayLabel.isEmpty {
                    self?.lastPredictionSummary = "Showed \(pred.displayLabel)"
                } else {
                    self?.lastPredictionSummary = "Ready for your next upload"
                }
            }
            monitor.recentUploadsProvider = { [weak self] domain in
                guard let self, let ledger = self.ledger else { return [] }
                return (try? await ledger.recentUploadPaths(domain: domain, limit: 5)) ?? []
            }
            monitor.onUploadConfirmed = { [weak self] name, domain in
                Task { await self?.recordConfirmedUpload(fileName: name, domain: domain) }
            }
            uploadMonitor = monitor
            monitor.start()
        }

        restartWatcher()
        statusPollTask?.cancel()
        statusPollTask = Task { [weak self] in await self?.watchPermissions() }
    }

    func stopServices() {
        search.stop()
        indexing?.cancel()
        backgroundIndexTask?.cancel()
        backgroundIndexTask = nil
        watcherRestart?.cancel()
        lifecycleTimer?.cancel()
        lifecycleTask?.cancel()
        statusPollTask?.cancel()
        statusPollTask = nil
        installRetryTask?.cancel()
        installRetryTask = nil
        catchUpTask?.cancel()
        catchUpTask = nil
        warmUpTask?.cancel()
        warmUpTask = nil
        watcher?.stop()
        watcher = nil
        uploadMonitor?.stop()
        uploadMonitor = nil
    }

    func saveConfig() {
        do {
            try configStore.save(config)
        } catch {
            Self.logger.error("Failed to save config: \(error.localizedDescription)")
        }
        hasDownloadsAccess = Self.checkDownloadsAccess(url: config.watchDirectoryURL)
        lifecycleGeneration = UUID()
        lifecycleTask?.cancel()
        lifecycleProposals = []
        lifecycleSelection = []
        lifecycleReviewed = []
        restartWatcher()
    }

    func completeOnboarding() {
        config.onboardingCompleted = true
        saveConfig()
        startServices()
        startInitialOrganizeIfPending()
    }

    /// The upload helper is switched on but macOS hasn't granted Accessibility, so it can't see upload dialogs.
    var uploadHelperNeedsAccessibility: Bool {
        config.uploadFilteringEnabled && !isAccessibilityTrusted
    }

    /// Organizing needs the model. Kondo downloads it on its own, so this is only true
    /// after an install attempt failed and Kondo is waiting to try again.
    var modelInstallStalled: Bool {
        !isModelReady && !isDownloadingModel
    }

    var modelDownloadPercent: Int? {
        guard isDownloadingModel, let progress = downloadProgress else { return nil }
        return Int((progress.fractionCompleted * 100).rounded())
    }

    func refreshPermissions() {
        // Assign only on change so polling doesn't invalidate observing views twice a second.
        let trusted = AccessibilityTools.isTrusted()
        if trusted != isAccessibilityTrusted { isAccessibilityTrusted = trusted }
        let access = Self.checkDownloadsAccess(url: config.watchDirectoryURL)
        if access != hasDownloadsAccess {
            hasDownloadsAccess = access
            // A user who granted folder access late still gets the first-run pass.
            if access { startInitialOrganizeIfPending() }
        }
    }

    /// Polls permissions for as long as the calling task lives, e.g. while onboarding is on screen,
    /// so a switch flipped in System Settings shows up without Kondo needing focus first.
    func watchPermissions() async {
        while !Task.isCancelled {
            refreshPermissions()
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    func requestAccessibilityPermission() {
        isAccessibilityTrusted = AccessibilityTools.requestPermissionAndOpenSettings()
    }

    func checkDownloadsFolderAccess() {
        hasDownloadsAccess = Self.checkDownloadsAccess(url: config.watchDirectoryURL)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        config.launchAtLogin = enabled
        saveConfig()
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Self.logger.warning("SMAppService update failed: \(error.localizedDescription)")
        }
    }

    static let setupSize = ByteCountFormatter.string(
        fromByteCount: ModelSpec.modelFile.expectedBytes + ModelSpec.embeddingFile.expectedBytes,
        countStyle: .file
    )

    func installModel() {
        guard !isModelReady, !isDownloadingModel else { return }
        installRetryTask?.cancel()
        installRetryTask = nil
        downloadProgress = nil
        isDownloadingModel = true
        downloadError = nil
        installAttempts += 1
        let manager = modelManager
        Task { [self] in
            do {
                try await manager.downloadModels { progress in
                    Task { @MainActor in
                        self.downloadProgress = progress
                    }
                }
                guard manager.isModelReady() else { throw DecisionEngineError.modelNotDownloaded }
                self.isModelReady = true
                self.isDownloadingModel = false
                self.installAttempts = 0
                self.statusMessage = "Ready to organize downloads"
                self.recheckDeferredFiles()
                self.scheduleBackgroundIndexing()
                self.startInitialOrganizeIfPending()
                self.prefetchVisionAdapter()
                self.prefetchEmbeddingModel()
            } catch {
                Self.logger.error("Model download failed: \(Self.technicalDescription(of: error))")
                self.isDownloadingModel = false
                if Self.isOutOfSpace(error) {
                    self.downloadError = "Setup needs about \(Self.setupSize) of free space. Free up space, then try again."
                    return
                }
                self.downloadError = Self.installFailureMessage(for: error)
                self.scheduleInstallRetry()
            }
        }
    }

    /// Retries quietly with backoff (30 s, 2 min, then every 10 min) so a dropped connection
    /// doesn't leave organizing off until someone notices.
    private func scheduleInstallRetry() {
        let delays: [Duration] = [.seconds(30), .seconds(120)]
        let delay = installAttempts <= delays.count ? delays[installAttempts - 1] : .seconds(600)
        installRetryTask?.cancel()
        installRetryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.installModel()
        }
    }

    private static func installFailureMessage(for error: Error) -> String {
        if (error as? URLError)?.code == .notConnectedToInternet {
            return "Setup didn’t finish because you’re offline. Kondo will try again soon."
        }
        return "Setup didn’t finish. Kondo will try again soon."
    }

    private static func isOutOfSpace(_ error: Error) -> Bool {
        let nsError = error as NSError
        return (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError)
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC))
    }

    nonisolated static func technicalDescription(of error: Error) -> String {
        (error as? DecisionEngineError)?.technicalDetail ?? String(describing: error)
    }

    func refreshOperations() async {
        guard let ledger else { return }
        if let ops = try? await ledger.listOperations(limit: 50, includeUndone: true) {
            recentOperations = ops
        }
    }

    func undoLastOperation() {
        guard let ledger else { return }
        Task {
            do {
                let undone = try await ledger.undoLast(count: 1)
                if let first = undone.first {
                    statusMessage = "Undid \(URL(fileURLWithPath: first.sourcePath).lastPathComponent)"
                } else {
                    statusMessage = "Nothing to undo"
                }
                await refreshOperations()
                await catalog.update(paths: undone.flatMap { [$0.sourcePath, $0.destPath] }, rescan: false)
            } catch {
                statusMessage = "Undo failed: \(error.localizedDescription)"
            }
        }
    }

    func undoOperation(id: Int64) {
        guard let ledger else { return }
        Task {
            do {
                if let undone = try await ledger.undoOperation(id: id) {
                    statusMessage = "Undid \(URL(fileURLWithPath: undone.sourcePath).lastPathComponent)"
                    await catalog.update(paths: [undone.sourcePath, undone.destPath], rescan: false)
                }
                await refreshOperations()
            } catch {
                statusMessage = "Undo failed: \(error.localizedDescription)"
            }
        }
    }

    /// One-time automatic pass over the newest untagged files so the first run ends
    /// with a result in Finder. Only ever applies Finder tags (tags mode) — a mode that
    /// moves files keeps requiring the explicit Organize Now button.
    private func startInitialOrganizeIfPending() {
        guard config.onboardingCompleted,
              !UserDefaults.standard.bool(forKey: "didInitialOrganize"),
              hasDownloadsAccess,
              config.mode == .tags else { return }
        guard isModelReady else {
            // The summary promises the pass; the model-ready hook delivers it.
            initialOrganizePhase = .waiting
            return
        }
        tagRecentDownloads(asInitialOrganize: true)
    }

    /// Builds the zero-model preview once, during the download window, so first-run
    /// surfaces can show what the deterministic tier already sees. Re-checks after
    /// each await so overlapping invocations never build twice.
    func buildReadyNowPreviewIfNeeded() async {
        guard readyNowPreview == nil, !isModelReady else { return }
        let files = await catalog.snapshot()
        guard readyNowPreview == nil else { return }
        readyNowPreview = await ReadyNowPreview.build(files: files)
    }

    func tagRecentDownloads(limit: Int = 10, asInitialOrganize: Bool = false) {
        guard !isTaggingRecent else {
            // A manual pass is mid-flight; the pending initial pass retries when it ends.
            if asInitialOrganize {
                if case .finished = initialOrganizePhase {} else { initialOrganizePhase = .waiting }
            }
            return
        }
        // Consumed only once the pass has actually started, so a collision with a
        // manual pass can never burn the one-time run.
        if asInitialOrganize {
            UserDefaults.standard.set(true, forKey: "didInitialOrganize")
            initialOrganizePhase = .running(done: 0, total: 0)
        }
        isTaggingRecent = true
        statusMessage = "Organizing recent downloads…"
        let watchURL = config.watchDirectoryURL
        let currentConfig = config
        let engineRef = engine
        let ledgerRef = ledger

        Task {
            defer {
                isTaggingRecent = false
                if initialOrganizePhase == .waiting { startInitialOrganizeIfPending() }
                if case .finished = initialOrganizePhase { scheduleCatchUpTagging() }
            }
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(
                at: watchURL,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                statusMessage = "Could not read \(watchURL.path)"
                if asInitialOrganize { initialOrganizePhase = .finished(count: 0) }
                return
            }

            var files = entries
                .filter { url in
                    let ext = url.pathExtension.lowercased()
                    guard !FileExtensionSets.temporary.contains(ext) else { return false }
                    return (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                }
                .sorted { lhs, rhs in
                    let d1 = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    let d2 = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    return d1 > d2
                }
                .filter { FinderTags.readTagNames(at: $0).isEmpty }

            // The deterministic installer rule never consults the model, so before the
            // model is ready the manual pass covers installers only.
            if !isModelReady {
                files = files.filter { FileExtensionSets.installers.contains($0.pathExtension.lowercased()) }
                if files.isEmpty {
                    statusMessage = "No installers to organize yet. Other files follow once setup finishes."
                    if asInitialOrganize { initialOrganizePhase = .finished(count: 0) }
                    return
                }
            }
            files = Array(files.prefix(limit))

            let organizer = FileOrganizer(config: currentConfig, catalog: catalog)
            var processedCount = 0
            for fileURL in files {
                do {
                    let plan = try await organizer.plan(for: fileURL, in: watchURL, engine: engineRef)
                    _ = try await organizer.apply(plan: plan, ledger: ledgerRef)
                    processedCount += 1
                    if asInitialOrganize {
                        initialOrganizePhase = .running(done: processedCount, total: files.count)
                    }
                } catch {
                    statusMessage = "Stopped: \(error.localizedDescription)"
                    if asInitialOrganize { initialOrganizePhase = .finished(count: processedCount) }
                    await refreshOperations()
                    return
                }
            }
            await refreshOperations()
            await refreshActionItems()
            if asInitialOrganize {
                initialOrganizePhase = .finished(count: processedCount)
            }
            if processedCount > 0 {
                statusMessage = "Organized \(processedCount) recent \(processedCount == 1 ? "file" : "files")"
            } else if statusMessage == "Organizing recent downloads…" {
                statusMessage = "No untagged files found"
            }
        }
    }

    var indexing: Task<Void, Never>?
    var indexStatus = ""

    func indexExistingFiles() {
        guard indexing == nil, isModelReady else { return }
        backgroundIndexTask?.cancel()
        backgroundIndexTask = nil
        indexStatus = "Checking files…"
        indexing = Task {
            defer { indexing = nil }
            let supported = FileExtensionSets.images.union(["pdf", "txt", "md", "docx", "rtf", "epub"])
            let files = await catalog.snapshot().filter {
                $0.profile == nil && supported.contains($0.url.pathExtension.lowercased())
            }
            var completed = 0
            var failures = 0
            for file in files {
                if Task.isCancelled { break }
                indexStatus = "Indexing \(completed + failures + 1) of \(files.count)…"
                do {
                    try await catalog.indexFile(file, config: config, engine: engine)
                    completed += 1
                } catch {
                    failures += 1
                }
            }
            indexStatus = Task.isCancelled ? "Stopped after \(completed) files." :
                files.isEmpty ? "Index is up to date." : "Indexed \(completed) files. \(failures) failed."
            await refreshActionItems()
        }
    }

    func refreshActionItems() async {
        let files = await catalog.snapshot()
        var items: [ActionItem] = []
        for file in files {
            guard let actions = file.profile?.actions, !actions.isEmpty else { continue }
            for action in actions {
                let item = ActionItem(file: file, action: action)
                if !dismissedActionKeys.contains(item.dismissalKey) {
                    items.append(item)
                }
            }
        }
        items.sort {
            if $0.file.modified != $1.file.modified { return $0.file.modified > $1.file.modified }
            return $0.file.name < $1.file.name
        }
        actionItems = items
    }

    func scheduleBackgroundIndexing() {
        guard config.onboardingCompleted, isModelReady, hasDownloadsAccess,
              indexing == nil, backgroundIndexTask == nil else { return }
        let currentConfig = config
        let engineRef = engine
        let catalogRef = catalog
        backgroundIndexTask = Task(priority: .background) { [weak self] in
            defer { Task { @MainActor [weak self] in self?.backgroundIndexTask = nil } }
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            _ = await catalogRef.indexMissingSemanticEmbeddings(config: currentConfig)
            let supported = FileExtensionSets.images.union(["pdf", "txt", "md", "docx", "rtf", "epub"])
            let candidates = await catalogRef.snapshot()
                .filter { $0.profile == nil && supported.contains($0.url.pathExtension.lowercased()) }
                .sorted { $0.modified > $1.modified }
                .prefix(15)
            guard !candidates.isEmpty else { return }
            var indexedAny = false
            for file in candidates {
                if Task.isCancelled { break }
                let manualActive = await MainActor.run { [weak self] in self?.indexing != nil }
                if manualActive { break }
                if (try? await catalogRef.indexFile(file, config: currentConfig, engine: engineRef)) != nil {
                    indexedAny = true
                }
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { break }
            }
            if indexedAny, !Task.isCancelled {
                await self?.refreshActionItems()
            }
        }
    }

    func dismissActionItem(_ item: ActionItem) {
        dismissedActionKeys.insert(item.dismissalKey)
        UserDefaults.standard.set(Array(dismissedActionKeys), forKey: "dismissedActionItems")
        actionItems.removeAll { $0.id == item.id }
        _ = try? FinderTags.removeTags([item.action.displayName], from: item.file.url)
        Task { await catalog.update(paths: [item.file.id], rescan: false) }
    }

    func resetDismissedActionItems() {
        dismissedActionKeys.removeAll()
        UserDefaults.standard.removeObject(forKey: "dismissedActionItems")
        Task { await refreshActionItems() }
    }

    // MARK: - Exact Duplicates

    /// Rebuilds the deterministic duplicate list. Pure SHA-256, so it also works before
    /// the model is downloaded, making the first-run duplicate count actionable.
    func refreshDuplicateGroups() async {
        let files = await catalog.snapshot()
        duplicateGroups = await LifecycleReview.exactDuplicateGroups(files: files)
        let liveIDs = Set(duplicateGroups.flatMap { $0.duplicates.map(\.id) })
        duplicateSelection.formIntersection(liveIDs)
    }

    func archiveSelectedDuplicates() {
        guard !isArchiving, let ledger else { return }
        let selected = duplicateGroups.flatMap(\.duplicates).filter { duplicateSelection.contains($0.id) }
        guard !selected.isEmpty else { return }
        isArchiving = true
        Task {
            defer { isArchiving = false }
            let batchID = UUID()
            var completed = 0
            var failures = 0
            for duplicate in selected {
                // Identical bytes are a proof, so confidence is 1.0; the keeper is an
                // equal copy, not a newer revision, so no replacement URL is claimed.
                guard let proposal = LifecycleProposal(
                    url: duplicate.url,
                    reason: .duplicate,
                    confidence: 1.0,
                    usefulness: 0
                ) else {
                    failures += 1
                    continue
                }
                do {
                    let op = try await ledger.archive(proposal, batchID: batchID)
                    completed += 1
                    duplicateSelection.remove(duplicate.id)
                    await catalog.update(paths: [op.sourcePath, op.destPath], rescan: false)
                } catch {
                    failures += 1
                }
            }
            duplicateStatus = "Archived \(Self.count(completed, "duplicate")). \(failures) skipped or failed. Undo in Activity."
            await refreshOperations()
            await refreshDuplicateGroups()
        }
    }

    // MARK: - Upload Memory

    private func recordConfirmedUpload(fileName: String, domain: String) async {
        guard let ledger else { return }
        // Panel rows can append extra columns after a tab; the file name comes first.
        let name = fileName.components(separatedBy: "\t").first ?? fileName
        let files = await catalog.snapshot()
        let matches = files.filter { $0.name == name }
        guard matches.count == 1, let file = matches.first else { return }
        try? await ledger.recordUpload(path: file.id, domain: domain)
        Self.logger.info("Remembered confirmed upload for \(domain, privacy: .private(mask: .hash))")
    }

    // MARK: - Warm-Up & Prefetch

    /// Warms llama-server shortly after launch so the first interactive model use of the
    /// session doesn't pay the server start while the user waits.
    private func prewarmEngine() {
        guard isModelReady else { return }
        warmUpTask?.cancel()
        warmUpTask = Task(priority: .background) { [engine] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            await engine.warmUp()
        }
    }

    private func warmEngineIfReady() {
        guard isModelReady else { return }
        Task(priority: .background) { [engine] in await engine.warmUp() }
    }

    /// Fetches the deferred vision adapter once the main model is ready, so the first
    /// image-bearing request restarts the server for a few seconds instead of
    /// downloading 203 MB mid-interaction. Failure is fine: first use retries.
    private func prefetchVisionAdapter() {
        guard isModelReady, !modelManager.isVisionReady() else { return }
        Task(priority: .background) { [modelManager] in
            do {
                try await modelManager.downloadVisionModel()
                Self.logger.info("Vision adapter prefetched")
            } catch {
                Self.logger.warning("Vision adapter prefetch failed; it will download on first use instead")
            }
        }
    }

    /// Existing installations already count as model-ready, so their semantic search
    /// model is filled in once in the background. New installations download it during setup.
    private func prefetchEmbeddingModel() {
        guard isModelReady, !modelManager.isEmbeddingReady() else { return }
        let currentConfig = config
        Task(priority: .background) { [modelManager, catalog, currentConfig] in
            do {
                try await modelManager.downloadEmbeddingModel()
                _ = await catalog.indexMissingSemanticEmbeddings(config: currentConfig)
                Self.logger.info("Embedding model prefetched")
            } catch {
                Self.logger.warning("Embedding model prefetch failed; semantic search will retry on the next launch")
            }
        }
    }

    /// Tags files that arrived while Kondo wasn't running, so a quit or reboot gap never
    /// leaves new downloads permanently untagged. The first observed launch records the
    /// baseline and catches nothing, deliberately: it must not organize an existing
    /// user's history in one sweep. Skipped while the first-run pass is still pending.
    private func scheduleCatchUpTagging() {
        // The first-run pass must be fully done (or long past) before a sweep runs.
        let initialPassSettled: Bool
        switch initialOrganizePhase {
        case nil, .finished: initialPassSettled = true
        default: initialPassSettled = false
        }
        guard config.onboardingCompleted,
              UserDefaults.standard.bool(forKey: "didInitialOrganize"),
              initialPassSettled,
              isModelReady,
              hasDownloadsAccess,
              config.mode == .tags,
              catchUpTask == nil else { return }
        let lastRun = UserDefaults.standard.double(forKey: "lastCatchUpDate")
        guard lastRun > 0 else {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "lastCatchUpDate")
            return
        }
        let since = Date(timeIntervalSince1970: lastRun)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "lastCatchUpDate")
        let watchURL = config.watchDirectoryURL
        let currentConfig = config
        let engineRef = engine
        let ledgerRef = ledger
        catchUpTask = Task(priority: .background) { [weak self, catalog] in
            defer { Task { @MainActor [weak self] in self?.catchUpTask = nil } }
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(
                at: watchURL,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            func modifiedDate(_ url: URL) -> Date {
                (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            }
            let pending = entries
                .filter { url in
                    let ext = url.pathExtension.lowercased()
                    guard !FileExtensionSets.temporary.contains(ext),
                          (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                          modifiedDate(url) > since,
                          FinderTags.readTagNames(at: url).isEmpty else { return false }
                    return true
                }
                .sorted { modifiedDate($0) > modifiedDate($1) }
                .prefix(100)
            guard !pending.isEmpty else { return }
            Self.logger.info("Catch-up pass over \(pending.count) files that arrived while Kondo was off")
            let organizer = FileOrganizer(config: currentConfig, catalog: catalog)
            for fileURL in pending {
                if Task.isCancelled { return }
                if let ledgerRef, (try? await ledgerRef.isFileSeen(url: fileURL)) == true { continue }
                do {
                    let plan = try await organizer.plan(for: fileURL, in: watchURL, engine: engineRef)
                    _ = try await organizer.apply(plan: plan, ledger: ledgerRef)
                } catch {
                    Self.logger.error("Catch-up skipped \(fileURL.lastPathComponent): \(Self.technicalDescription(of: error))")
                }
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            }
            await self?.refreshOperations()
            await self?.refreshActionItems()
        }
    }

    // MARK: - Private Helpers

    func reviewLifecycle() {
        guard lifecycleTask == nil, !isArchiving, isModelReady, config.workspaceSettings.lifecycleEnabled else { return }
        let currentGeneration = lifecycleGeneration
        let currentConfig = config
        lifecycleStatus = "Checking up to 20 files…"
        lifecycleTask = Task {
            defer { lifecycleTask = nil }
            do {
                await catalog.rebuild()
                let files = await catalog.snapshot()
                let eligible = files.filter {
                    Date().timeIntervalSince($0.modified) >= 86400 && !lifecycleReviewed.contains($0.id)
                }
                if eligible.isEmpty { lifecycleReviewed = [] }
                let excluded = lifecycleReviewed.union(lifecycleProposals.map { $0.url.path })
                let candidates = LifecycleReview.candidates(files: files, excluding: excluded)
                let proposals = try await LifecycleReview.propose(files: files, config: currentConfig,
                    engine: engine, excluding: excluded)
                try Task.checkCancellation()
                guard currentGeneration == lifecycleGeneration else { return }
                lifecycleReviewed.formUnion(candidates.map(\.id))
                lifecycleProposals += proposals
                lifecycleStatus = proposals.isEmpty ? "No new archive suggestions. Nothing was changed." :
                    "\(Self.count(lifecycleProposals.count, "suggestion")) ready for review. Nothing was changed."
            } catch is CancellationError {
                lifecycleStatus = "Review stopped. Nothing was changed."
            } catch {
                lifecycleStatus = "Review failed: \(error.localizedDescription)"
            }
        }
    }

    func archiveSelectedProposals() {
        guard !isArchiving, lifecycleTask == nil, let ledger else { return }
        let selected = lifecycleProposals.filter { lifecycleSelection.contains($0.id) }
        guard !selected.isEmpty else { return }
        isArchiving = true
        Task {
            defer { isArchiving = false }
            let batchID = UUID()
            var completed = 0
            var failures = 0
            for proposal in selected {
                do {
                    let op = try await ledger.archive(proposal, batchID: batchID)
                    completed += 1
                    lifecycleProposals.removeAll { $0.id == proposal.id }
                    lifecycleSelection.remove(proposal.id)
                    await catalog.update(paths: [op.sourcePath, op.destPath], rescan: false)
                } catch {
                    failures += 1
                }
            }
            lifecycleStatus = "Archived \(Self.count(completed, "file")). \(failures) skipped or failed. Undo in Activity."
            await refreshOperations()
        }
    }

    private func startLifecycleTimer() {
        lifecycleTimer?.cancel()
        guard config.workspaceSettings.lifecycleEnabled else { return }
        lifecycleTimer = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(60))
                while !Task.isCancelled {
                    self?.reviewLifecycle()
                    try await Task.sleep(for: .seconds(86400))
                }
            } catch {}
        }
    }

    private func restartWatcher() {
        watcherRestart?.cancel()
        watcher?.stop()
        watcher = nil
        startLifecycleTimer()
        guard config.onboardingCompleted else { return }

        let watchURL = config.watchDirectoryURL
        let currentConfig = config
        let engineRef = engine
        let ledgerRef = ledger

        watcherRestart = Task { [self] in
        await catalog.configure(roots: currentConfig.captureDirectoryURLs, config: currentConfig)
        guard !Task.isCancelled else { return }
        unavailableCapturePaths = currentConfig.captureDirectoryURLs.filter {
            (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) == nil
        }.map(\.path)
        let newWatcher = DownloadsWatcher(
            watchDirectoryURL: watchURL,
            additionalDirectories: currentConfig.captureDirectoryURLs.filter { $0 != watchURL },
            stabilizeSeconds: currentConfig.stabilizeSeconds,
            gracePeriodSeconds: currentConfig.gracePeriodSeconds,
            catalog: catalog
        ) { [weak self, catalog] fileURL in
            await catalog.update(paths: [fileURL.path], rescan: false)
            // A fresh download predicts an upload minutes later; keep the engine warm so
            // the picker never cold-starts, even when this file never consults the model.
            await self?.warmEngineIfReady()
            guard !Task.isCancelled else { return }
            guard fileURL.deletingLastPathComponent().resolvingSymlinksInPath() == watchURL.resolvingSymlinksInPath() else {
                // Capture-root indexing needs the model, so it stays deferred until ready.
                guard await self?.readyToProcess(fileURL, allowingRuleTier: false) == true else { return }
                guard let file = await catalog.snapshot().first(where: {
                    $0.url.resolvingSymlinksInPath() == fileURL.resolvingSymlinksInPath()
                }) else { return }
                do { try await catalog.indexFile(file, config: currentConfig, engine: engineRef) }
                catch { Self.logger.error("Capture indexing failed: \(Self.technicalDescription(of: error))") }
                return
            }
            guard await self?.readyToProcess(fileURL) == true else { return }
            if let ledgerRef, (try? await ledgerRef.isFileSeen(url: fileURL)) == true {
                return
            }
            let organizer = FileOrganizer(config: currentConfig, catalog: catalog)
            do {
                let plan = try await organizer.plan(for: fileURL, in: watchURL, engine: engineRef)
                try Task.checkCancellation()
                _ = try await organizer.apply(plan: plan, ledger: ledgerRef)
                await MainActor.run { [weak self] in
                    self?.statusMessage = "Organized \(fileURL.lastPathComponent) → \(plan.tags.joined(separator: ", "))"
                    Task {
                        await self?.refreshOperations()
                        await self?.refreshActionItems()
                    }
                }
            } catch {
                Self.logger.error("Failed to organize \(fileURL.lastPathComponent): \(Self.technicalDescription(of: error))")
                if case DecisionEngineError.modelNotDownloaded = error {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.deferredFiles.insert(fileURL)
                        self.isModelReady = false
                        self.installModel()
                    }
                }
            }
        }
        newWatcher.start()
        watcher = newWatcher
        recheckDeferredFiles()
        }
    }

    private func readyToProcess(_ file: URL, allowingRuleTier: Bool = true) -> Bool {
        // The deterministic installer rule plans without the model, so installers
        // arriving during setup are tagged immediately instead of deferred. Paths
        // that need the model regardless (capture indexing) pass allowingRuleTier: false.
        if isModelReady
            || (allowingRuleTier && FileExtensionSets.installers.contains(file.pathExtension.lowercased())) {
            return true
        }
        deferredFiles.insert(file)
        return false
    }

    private func recheckDeferredFiles() {
        guard isModelReady, let watcher, !deferredFiles.isEmpty else { return }
        watcher.recheck(deferredFiles)
        deferredFiles.removeAll()
    }

    private static func checkDownloadsAccess(url: URL) -> Bool {
        guard let directory = opendir(url.path) else { return false }
        closedir(directory)
        return true
    }
}
