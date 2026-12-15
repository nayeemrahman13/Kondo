import CoreServices
import Foundation
import OSLog

public final class DownloadsWatcher: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.kondo.app", category: "DownloadsWatcher")

    private let watchDirectoryURLs: [URL]
    private let stabilizeSeconds: Double
    private let gracePeriodSeconds: Double
    private let catalog: FileCatalog?
    private let onFileReady: @Sendable (URL) async -> Void

    private let queue = DispatchQueue(label: "com.kondo.app.downloads-watcher")
    private let queueKey = DispatchSpecificKey<Void>()
    private final class StreamContext {
        weak var owner: DownloadsWatcher?
        init(_ owner: DownloadsWatcher) { self.owner = owner }
    }
    private var streamRef: FSEventStreamRef?
    private var pendingTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    public init(
        watchDirectoryURL: URL,
        additionalDirectories: [URL] = [],
        stabilizeSeconds: Double = 2.0,
        gracePeriodSeconds: Double = 15.0,
        catalog: FileCatalog? = nil,
        onFileReady: @escaping @Sendable (URL) async -> Void
    ) {
        self.watchDirectoryURLs = Array(Set(([watchDirectoryURL] + additionalDirectories).map(FileCatalog.canonical)))
        self.stabilizeSeconds = max(0.25, stabilizeSeconds)
        self.gracePeriodSeconds = max(0.0, gracePeriodSeconds)
        self.catalog = catalog
        self.onFileReady = onFileReady
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit {
        stop()
    }

    public func start() {
        queue.sync {
            guard streamRef == nil else { return }
            let paths = watchDirectoryURLs.map(\.path) as CFArray
            // The stream owns the callback context without keeping the watcher alive.
            let box = StreamContext(self)
            defer { withExtendedLifetime(box) {} }
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(box).toOpaque(),
                retain: { pointer in
                    guard let pointer else { return nil }
                    _ = Unmanaged<StreamContext>.fromOpaque(pointer).retain()
                    return pointer
                },
                release: { pointer in
                    if let pointer { Unmanaged<StreamContext>.fromOpaque(pointer).release() }
                },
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
                Self.logger.error("Failed to create capture FSEventStream")
                return
            }
            FSEventStreamSetDispatchQueue(stream, queue)
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                return
            }
            if let catalog { Task { await catalog.rebuild() } }
            streamRef = stream
            Self.logger.info("Started watching \(self.watchDirectoryURLs.count) capture folders")
        }
    }

    public func stop() {
        // A callback can drop the last strong reference on this queue.
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopOnQueue()
        } else {
            queue.sync { stopOnQueue() }
        }
    }

    private func stopOnQueue() {
        if let stream = streamRef {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            streamRef = nil
        }
        for pending in pendingTasks.values { pending.task.cancel() }
        pendingTasks.removeAll()
    }

    private static let fsEventsCallback: FSEventStreamCallback = { stream, info, numEvents, eventPaths, flags, _ in
        guard let info else { return }
        guard let watcher = Unmanaged<StreamContext>.fromOpaque(info).takeUnretainedValue().owner,
              watcher.streamRef == stream else { return }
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

    /// Files deferred during setup may have moved, changed, or left the watched roots.
    public func recheck(_ files: Set<URL>) {
        queue.async { [weak self] in
            guard let self, self.streamRef != nil else { return }
            for file in files {
                self.handleEvent(path: file.path, grace: self.pendingTasks[file.path] == nil ? 0 : nil)
            }
        }
    }

    private func handleEvent(path: String, grace: Double? = nil) {
        // FSEvents reports real paths, matching the canonical roots.
        let url = URL(fileURLWithPath: path)
        guard watchDirectoryURLs.contains(where: { root in
            let parts = url.pathComponents.dropFirst(root.pathComponents.count)
            return url.path.hasPrefix(root.path + "/") && (1...2).contains(parts.count)
                && !parts.contains(where: { $0.hasPrefix(".") })
        }) else {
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
        pendingTasks[key]?.task.cancel()

        let stabilize = stabilizeSeconds
        let delay = grace ?? gracePeriodSeconds
        let callback = onFileReady

        let id = UUID()
        let task = Task { [weak self] in
            defer { self?.clearPending(key: key, id: id) }
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard !Task.isCancelled else { return }

            guard await Self.waitUntilStable(url: url, interval: stabilize) else {
                return
            }
            guard !Task.isCancelled else { return }

            await callback(url)
        }
        pendingTasks[key] = (id, task)
    }

    private func clearPending(key: String, id: UUID) {
        queue.async { [weak self] in
            guard self?.pendingTasks[key]?.id == id else { return }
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
