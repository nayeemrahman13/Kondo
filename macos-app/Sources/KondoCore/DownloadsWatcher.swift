import CoreServices
import Foundation
import OSLog

public final class DownloadsWatcher: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.kondo.app", category: "DownloadsWatcher")

    private let watchDirectoryURL: URL
    private let stabilizeSeconds: Double
    private let gracePeriodSeconds: Double
    private let catalog: FileCatalog?
    private let onFileReady: @Sendable (URL) async -> Void

    private let queue = DispatchQueue(label: "com.kondo.app.downloads-watcher")
    private var streamRef: FSEventStreamRef?
    private var pendingTasks: [String: Task<Void, Never>] = [:]

    public init(
        watchDirectoryURL: URL,
        stabilizeSeconds: Double = 2.0,
        gracePeriodSeconds: Double = 15.0,
        catalog: FileCatalog? = nil,
        onFileReady: @escaping @Sendable (URL) async -> Void
    ) {
        self.watchDirectoryURL = watchDirectoryURL.standardizedFileURL
        self.stabilizeSeconds = max(0.25, stabilizeSeconds)
        self.gracePeriodSeconds = max(0.0, gracePeriodSeconds)
        self.catalog = catalog
        self.onFileReady = onFileReady
    }

    deinit {
        stop()
    }

    public func start() {
        queue.sync {
            guard streamRef == nil else { return }
            let paths = [watchDirectoryURL.path] as CFArray
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagFileEvents |
                kFSEventStreamCreateFlagUseCFTypes |
                kFSEventStreamCreateFlagNoDefer
            )
            guard let stream = FSEventStreamCreate(
                kCFAllocatorDefault,
                Self.fsEventsCallback,
                &context,
                paths,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.5,
                flags
            ) else {
                Self.logger.error("Failed to create FSEventStream for \(self.watchDirectoryURL.path)")
                return
            }
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
            if let catalog { Task { await catalog.rebuild() } }
            streamRef = stream
            Self.logger.info("Started watching \(self.watchDirectoryURL.path)")
        }
    }

    public func stop() {
        queue.sync {
            if let stream = streamRef {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                streamRef = nil
            }
            for task in pendingTasks.values {
                task.cancel()
            }
            pendingTasks.removeAll()
        }
    }

    private static let fsEventsCallback: FSEventStreamCallback = { _, info, numEvents, eventPaths, flags, _ in
        guard let info else { return }
        let watcher = Unmanaged<DownloadsWatcher>.fromOpaque(info).takeUnretainedValue()
        let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
        guard let paths = cfArray as? [String] else { return }
        if let catalog = watcher.catalog {
            let rescan = (0..<numEvents).contains {
                flags[$0] & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0
            }
            Task { await catalog.update(paths: paths, rescan: rescan) }
        }
        for idx in 0..<min(numEvents, paths.count) {
            watcher.handleEvent(path: paths[idx])
        }
    }

    private func handleEvent(path: String) {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        // Only watch direct top-level files in watchDirectoryURL
        guard url.deletingLastPathComponent().standardizedFileURL == watchDirectoryURL else {
            return
        }
        let name = url.lastPathComponent
        guard !name.isEmpty, !name.hasPrefix(".") else { return }
        let ext = url.pathExtension.lowercased()
        guard !FileExtensionSets.temporary.contains(ext) else { return }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return
        }

        let key = url.path
        pendingTasks[key]?.cancel()

        let stabilize = stabilizeSeconds
        let grace = gracePeriodSeconds
        let callback = onFileReady

        pendingTasks[key] = Task { [weak self] in
            if grace > 0 {
                try? await Task.sleep(for: .seconds(grace))
            }
            guard !Task.isCancelled else { return }

            guard await Self.waitUntilStable(url: url, interval: stabilize) else {
                return
            }
            guard !Task.isCancelled else { return }

            await callback(url)
            self?.clearPending(key: key)
        }
    }

    private func clearPending(key: String) {
        queue.async { [weak self] in
            self?.pendingTasks.removeValue(forKey: key)
        }
    }

    private static func waitUntilStable(url: URL, interval: Double) async -> Bool {
        let fm = FileManager.default
        var previousSize: Int64 = -1
        for _ in 0..<10 {
            guard fm.fileExists(atPath: url.path) else { return false }
            let attrs = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            if size == previousSize && size >= 0 {
                return true
            }
            previousSize = size
            try? await Task.sleep(for: .seconds(interval))
            if Task.isCancelled { return false }
        }
        return fm.fileExists(atPath: url.path)
    }
}
