import AppKit
import Foundation
import KondoCore
import Observation
import OSLog
import ServiceManagement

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
    private let engine: LlamaServerEngine
    private var ledger: Ledger?
    private var watcher: DownloadsWatcher?
    private var uploadMonitor: UploadPickerMonitor?
    private var statusPollTask: Task<Void, Never>?

    init(configStore: ConfigStore = ConfigStore()) {
        self.configStore = configStore
        let loaded = configStore.load()
        self.config = loaded
        self.catalog = FileCatalog(root: loaded.watchDirectoryURL)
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
        }

        if uploadMonitor == nil {
            let monitor = UploadPickerMonitor(
                configProvider: { [weak self] in self?.config ?? KondoConfig() },
                engineProvider: { [weak self] in self?.engine }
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

    func shutdownServices() {
        search.stop()
        statusPollTask?.cancel()
        statusPollTask = nil
        watcher?.stop()
        watcher = nil
        uploadMonitor?.stop()
        uploadMonitor = nil
        let engineRef = engine
        Task.detached {
            await engineRef.shutdown()
        }
    }

    func saveConfig() {
        do {
            try configStore.save(config)
        } catch {
            Self.logger.error("Failed to save config: \(error.localizedDescription)")
        }
        hasDownloadsAccess = Self.checkDownloadsAccess(url: config.watchDirectoryURL)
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

            let organizer = FileOrganizer(config: currentConfig)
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
            if processedCount > 0 {
                statusMessage = "Organized \(processedCount) recent \(processedCount == 1 ? "file" : "files")"
            } else if statusMessage == "Organizing recent downloads…" {
                statusMessage = "No untagged files found"
            }
        }
    }

    // MARK: - Private Helpers

    private func restartWatcher() {
        watcher?.stop()
        watcher = nil
        guard config.onboardingCompleted else { return }

        let watchURL = config.watchDirectoryURL
        let currentConfig = config
        let engineRef = engine
        let ledgerRef = ledger

        let newWatcher = DownloadsWatcher(
            watchDirectoryURL: watchURL,
            stabilizeSeconds: currentConfig.stabilizeSeconds,
            gracePeriodSeconds: currentConfig.gracePeriodSeconds,
            catalog: catalog
        ) { [weak self] fileURL in
            if let ledgerRef, (try? await ledgerRef.isFileSeen(url: fileURL)) == true {
                return
            }
            let organizer = FileOrganizer(config: currentConfig)
            do {
                let plan = try await organizer.plan(for: fileURL, in: watchURL, engine: engineRef)
                _ = try await organizer.apply(plan: plan, ledger: ledgerRef)
                await MainActor.run { [weak self] in
                    self?.statusMessage = "Organized \(fileURL.lastPathComponent) → \(plan.tags.joined(separator: ", "))"
                    Task { await self?.refreshOperations() }
                }
            } catch {
                Self.logger.error("Failed to organize \(fileURL.lastPathComponent): \(error.localizedDescription)")
            }
        }
        newWatcher.start()
        watcher = newWatcher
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
