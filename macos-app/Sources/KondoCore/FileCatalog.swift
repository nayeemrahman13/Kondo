import CryptoKit
import OSLog
import Foundation

/// Metadata only. No document contents or upload context are persisted.
public struct CatalogFile: Identifiable, Sendable, Equatable {
    let revision: DocumentRevision
    public internal(set) var profile: DocumentProfile?
    public let url: URL
    public let tags: [String]
    public let keywords: [String]
    public let modified: Date
    public var id: String { url.path }
    public var name: String { url.lastPathComponent }

    init?(_ url: URL) {
        guard !FileExtensionSets.temporary.contains(url.pathExtension.lowercased()),
              let values = try? url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .isHiddenKey, .contentModificationDateKey
              ]), values.isRegularFile == true, values.isSymbolicLink == false,
              values.isHidden != true else { return nil }
        guard let revision = DocumentRevision(url) else { return nil }
        self.revision = revision
        self.url = url
        modified = values.contentModificationDate ?? .distantPast
        tags = FinderTags.readTagNames(at: url)
        keywords = SpotlightKeywords.readKeywords(at: url)
    }
}

public actor FileCatalog {
    private let root: URL
    private let originalRoot: URL
    private var folders = Set<String>()
    private var entries: [String: CatalogFile] = [:]
    private var loaded = false

    private static let logger = Logger(subsystem: "com.kondo.app", category: "DocumentIndex")
    private var index: DocumentIndex
    private var pending: [DocumentRevision: Task<SystemOneResponse, Error>] = [:]
    private var pruneTask: Task<Void, Never>?

    public init(root: URL, cacheDirectory: URL? = nil, config: KondoConfig = KondoConfig()) {
        index = DocumentIndex(directory: cacheDirectory, config: config)
        originalRoot = root.standardizedFileURL
        if let path = realpath(root.path, nil) {
            defer { free(path) }
            self.root = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        } else {
            self.root = originalRoot
        }
    }

    public func snapshot() -> [CatalogFile] {
        if !loaded { rebuild() }
        return entries.values.map { entry in
            var file = entry
            file.profile = index.profiles[file.revision]
            return file
        }
    }

    public func rebuild() {
        folders.removeAll()
        let result = Self.scan(root)
        entries = Dictionary(result.files.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        folders = result.directories
        loaded = result.success
        for file in result.files { index.restore(file.revision) }
        schedulePrune()
    }

    static func scan(_ root: URL) -> (files: [CatalogFile], directories: Set<String>, success: Bool) {
        var folders = Set<String>()
        var result: [CatalogFile] = []
        guard let files = FileManager.default.enumerator(at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return ([], [], false) }
        for case let url as URL in files {
            if files.level >= 2 {
                files.skipDescendants()
            } else if url.hasDirectoryPath {
                folders.insert(url.path)
            }
            if let file = CatalogFile(url) { result.append(file) }
        }
        return (result, folders, true)
    }

    /// A directory rename or a dropped event can change an entire subtree.
    public func update(paths: [String], rescan: Bool) {
        guard loaded, !rescan else { rebuild(); return }
        for path in Set(paths) {
            var url = URL(fileURLWithPath: path)
            if originalRoot != root, url.path.hasPrefix(originalRoot.path + "/") {
                url = root.appendingPathComponent(String(url.path.dropFirst(originalRoot.path.count + 1)))
            }
            guard url.path.hasPrefix(root.path + "/") else { continue }
            let parts = url.pathComponents.dropFirst(root.pathComponents.count)
            guard parts.count <= 2, !parts.contains(".."), !parts.contains(where: { $0.hasPrefix(".") }) else { continue }
            let parent = url.deletingLastPathComponent()
            if parts.count == 2 {
                guard let info = try? parent.resourceValues(forKeys: [
                    .isSymbolicLinkKey, .isPackageKey, .isHiddenKey
                ]), info.isSymbolicLink == false, info.isPackage != true, info.isHidden != true else {
                    entries.removeValue(forKey: url.path)
                    continue
                }
                folders.insert(parent.path)
            } else if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                        || folders.contains(url.path) {
                rebuild()
                return
            }
            entries[url.path] = CatalogFile(url)
            if let file = entries[url.path] { index.restore(file.revision) }
        }
        schedulePrune()
    }

    private func schedulePrune() {
        pruneTask?.cancel()
        pruneTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            await self?.prune()
        }
    }

    private func prune() {
        guard loaded else { return }
        index.prune(keeping: Set(entries.values.map(\.revision)))
    }

    public func clearProfiles() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        index.prune(keeping: [])
    }

    public func indexFile(_ file: CatalogFile, config: KondoConfig, engine: any DecisionEngine) async throws {
        guard entries[file.id]?.revision == file.revision,
              index.profiles[file.revision] == nil, DocumentRevision(file.url) == file.revision,
              file.url.deletingLastPathComponent().resolvingSymlinksInPath().pathComponents.starts(with: root.resolvingSymlinksInPath().pathComponents)
        else { return }
        try Task.checkCancellation()
        let evidence = await Self.extract(file.url, config: config)
        try Task.checkCancellation()
        _ = try await classify(url: file.url, revision: file.revision, evidence: evidence, config: config, engine: engine)
    }

    private static func extract(_ url: URL, config: KondoConfig) async -> ExtractedEvidence {
        FileExtractor.extract(from: url, maxTextChars: config.maxTextChars, maxImageEdge: config.maxImageEdge)
    }

    func classify(url: URL, revision: DocumentRevision, evidence: ExtractedEvidence,
                  config: KondoConfig, engine: any DecisionEngine) async throws -> SystemOneResponse {
        var digest = SHA256()
        digest.update(data: Data(evidence.renderStateText().utf8))
        if let image = evidence.imageDataURL { digest.update(data: Data(image.utf8)) }
        let hash = Data(digest.finalize())
        index.restore(revision)
        if let saved = index.profiles[revision], saved.contentHash == hash { return saved.response }
        if let task = pending[revision] { return try await task.value }
        let task = Task {
            let response = try await FileOrganizer.classify(evidence, config: config, engine: engine)
            try Task.checkCancellation()
            guard DocumentRevision(url) == revision else { throw CancellationError() }
            guard response.answers["category"]?.choice != nil else { return response }
            let profile = DocumentProfile(response: response, text: evidence.textPreview, config: config, contentHash: hash)
            do { try index.store(profile, revision: revision) }
            catch {
                index.profiles[revision] = profile
                Self.logger.error("Document index write failed. Using in-memory results.")
            }
            return response
        }
        pending[revision] = task
        defer { pending[revision] = nil }
        return try await task.value
    }
}
