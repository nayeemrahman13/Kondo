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

@Observable
final class AppState {
    private nonisolated static let logger = Logger(subsystem: "com.kondo.app", category: "AppState")

    var config: KondoConfig
    var isAccessibilityTrusted: Bool = false
    var hasDownloadsAccess: Bool = false
    var isModelReady: Bool = false
    var isDownloadingModel: Bool = false
    var downloadProgress: ModelDownloadProgress?
    var downloadError: String?
    var isTaggingRecent: Bool = false
    var statusMessage: String = "Ready"
    var lastPredictionSummary: String = "Ready for your next upload"
    var recentOperations: [OperationRecord] = []
    let search = SearchController()
    let updateManager = UpdateManager()

    let catalog: FileCatalog
    private let configStore: ConfigStore
    private let modelManager: ModelManager
    let engine: LlamaServerEngine
    private var ledger: Ledger?
    private var watcher: DownloadsWatcher?
    private var uploadMonitor: UploadPickerMonitor?
    private var statusPollTask: Task<Void, Never>?
    private var watcherRestart: Task<Void, Never>?
    private var lifecycleTimer: Task<Void, Never>?
    private var backgroundIndexTask: Task<Void, Never>?
    var lifecycleTask: Task<Void, Never>?
    var lifecycleProposals: [LifecycleProposal] = []
    var lifecycleSelection = Set<String>()
    var lifecycleStatus = ""
    private var lifecycleReviewed = Set<String>()
    private var lifecycleGeneration = UUID()
    var isArchiving = false
    var unavailableCapturePaths: [String] = []
    var actionItems: [ActionItem] = []
    private(set) var dismissedActionKeys: Set<String> = Set(
        UserDefaults.standard.stringArray(forKey: "dismissedActionItems") ?? []
    )

    static func count(_ n: Int, _ noun: String) -> String {
        "\(n) \(noun)\(n == 1 ? "" : "s")"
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
        self.catalog = FileCatalog(root: loaded.watchDirectoryURL,
            additionalRoots: loaded.captureDirectoryURLs.filter { $0 != loaded.watchDirectoryURL },
            cacheDirectory: KondoPaths.appSupportDirectory.appendingPathComponent("DocumentIndex"), config: loaded)
        self.modelManager = ModelManager()
        self.engine = LlamaServerEngine()
        self.ledger = try? Ledger()
        self.isAccessibilityTrusted = AccessibilityTools.isTrusted()
        self.hasDownloadsAccess = Self.checkDownloadsAccess(url: loaded.watchDirectoryURL)
    }

    func startServices() {
        search.start()
        Task {
            isModelReady = await modelManager.isModelReady()
            await refreshOperations()
            await refreshActionItems()
            scheduleBackgroundIndexing()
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
            uploadMonitor = monitor
            monitor.start()
        }

        restartWatcher()
        startPermissionPolling()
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
    }

    func refreshPermissions() {
        isAccessibilityTrusted = AccessibilityTools.isTrusted()
        hasDownloadsAccess = Self.checkDownloadsAccess(url: config.watchDirectoryURL)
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

    func downloadModel() {
        guard !isDownloadingModel else { return }
        downloadProgress = nil
        isDownloadingModel = true
        downloadError = nil
        let manager = modelManager
        Task { [self] in
            do {
                try await manager.downloadModels { progress in
                    Task { @MainActor in
                        self.downloadProgress = progress
                    }
                }
                self.isModelReady = await manager.isModelReady()
                self.isDownloadingModel = false
                self.statusMessage = "Ready to organize downloads"
                self.scheduleBackgroundIndexing()
            } catch {
                self.downloadError = error.localizedDescription
                self.isDownloadingModel = false
            }
        }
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

    func tagRecentDownloads(limit: Int = 10) {
        guard !isTaggingRecent else { return }
        isTaggingRecent = true
        statusMessage = "Organizing recent downloads…"
        let watchURL = config.watchDirectoryURL
        let currentConfig = config
        let engineRef = engine
        let ledgerRef = ledger

        Task {
            defer { isTaggingRecent = false }
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(
                at: watchURL,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                statusMessage = "Could not read \(watchURL.path)"
                return
            }

            let files = entries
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
                .prefix(limit)

            let organizer = FileOrganizer(config: currentConfig, catalog: catalog)
            var processedCount = 0
            for fileURL in files {
                if !FinderTags.readTagNames(at: fileURL).isEmpty {
                    continue
                }
                do {
                    let plan = try await organizer.plan(for: fileURL, in: watchURL, engine: engineRef)
                    _ = try await organizer.apply(plan: plan, ledger: ledgerRef)
                    processedCount += 1
                } catch {
                    statusMessage = "Stopped: \(error.localizedDescription)"
                    await refreshOperations()
                    return
                }
            }
            await refreshOperations()
            await refreshActionItems()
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
            guard fileURL.deletingLastPathComponent().resolvingSymlinksInPath() == watchURL.resolvingSymlinksInPath() else {
                guard let file = await catalog.snapshot().first(where: {
                    $0.url.resolvingSymlinksInPath() == fileURL.resolvingSymlinksInPath()
                }) else { return }
                do { try await catalog.indexFile(file, config: currentConfig, engine: engineRef) }
                catch { Self.logger.error("Capture indexing failed: \(error.localizedDescription)") }
                return
            }
            if let ledgerRef, (try? await ledgerRef.isFileSeen(url: fileURL)) == true {
                return
            }
            let organizer = FileOrganizer(config: currentConfig, catalog: catalog)
            do {
                let plan = try await organizer.plan(for: fileURL, in: watchURL, engine: engineRef)
                _ = try await organizer.apply(plan: plan, ledger: ledgerRef)
                await MainActor.run { [weak self] in
                    self?.statusMessage = "Organized \(fileURL.lastPathComponent) → \(plan.tags.joined(separator: ", "))"
                    Task {
                        await self?.refreshOperations()
                        await self?.refreshActionItems()
                    }
                }
            } catch {
                Self.logger.error("Failed to organize \(fileURL.lastPathComponent): \(error.localizedDescription)")
            }
        }
        newWatcher.start()
        watcher = newWatcher
        }
    }

    private func startPermissionPolling() {
        statusPollTask?.cancel()
        statusPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { break }
                self?.refreshPermissions()
            }
        }
    }

    private static func checkDownloadsAccess(url: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil
    }
}
