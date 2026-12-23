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
    public let added: Date
    public var id: String { url.path }
    public var name: String { url.lastPathComponent }
    public var revisionKey: String { revision.key }

    init?(_ url: URL) {
        guard !FileExtensionSets.temporary.contains(url.pathExtension.lowercased()),
              let values = try? url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .isHiddenKey, .contentModificationDateKey, .addedToDirectoryDateKey
              ]), values.isRegularFile == true, values.isSymbolicLink == false,
              values.isHidden != true else { return nil }
        guard let revision = DocumentRevision(url) else { return nil }
        self.revision = revision
        self.url = url
        added = values.addedToDirectoryDate ?? .distantPast
        modified = values.contentModificationDate ?? .distantPast
        tags = FinderTags.readTagNames(at: url)
        keywords = SpotlightKeywords.readKeywords(at: url)
    }
}

public actor FileCatalog {
    private var roots: [URL]
    private var originalRoots: [URL]
    private let cacheDirectory: URL?
    private var generation = UUID()
    private var folders = Set<String>()
    private var entries: [String: CatalogFile] = [:]
    private var loaded = false

    private static let logger = Logger(subsystem: "com.kondo.app", category: "DocumentIndex")
    private var index: DocumentIndex
    private let semanticEmbedder: (any SemanticEmbeddingEngine)?
    private var pending: [DocumentRevision: Task<SystemOneResponse, Error>] = [:]
    private var pruneTask: Task<Void, Never>?

    public init(root: URL, additionalRoots: [URL] = [], cacheDirectory: URL? = nil, config: KondoConfig = KondoConfig(),
                semanticEmbedder: (any SemanticEmbeddingEngine)? = nil) {
        index = DocumentIndex(directory: cacheDirectory, config: config)
        self.semanticEmbedder = semanticEmbedder
        self.cacheDirectory = cacheDirectory
        originalRoots = ([root] + additionalRoots).map(\.standardizedFileURL)
        roots = originalRoots.map(Self.canonical)
    }

    /// `resolvingSymlinksInPath` strips `/private`, while FSEvents and enumerators report it.
    static func canonical(_ url: URL) -> URL {
        guard let path = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    static func hasNoSymlinks(_ url: URL) -> Bool {
        canonical(url).path == url.absoluteURL.path
    }

    public func configure(roots: [URL], config: KondoConfig) {
        generation = UUID()
        for task in pending.values { task.cancel() }
        pending.removeAll()
        originalRoots = roots.map(\.standardizedFileURL)
        self.roots = originalRoots.map(Self.canonical)
        index = DocumentIndex(directory: cacheDirectory, config: config)
        rebuild()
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
        entries.removeAll()
        for root in Set(roots) {
            let result = Self.scan(root)
            for file in result.files {
                entries[file.id] = file
                index.restore(file.revision)
            }
            folders.formUnion(result.directories)
        }
        loaded = true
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
            for (original, root) in zip(originalRoots, roots) where original != root {
                if url.path.hasPrefix(original.path + "/") {
                    url = root.appendingPathComponent(String(url.path.dropFirst(original.path.count + 1)))
                    break
                }
            }
            if roots.contains(url) { rebuild(); return }
            guard let root = roots.filter({ url.path.hasPrefix($0.path + "/") })
                .min(by: { url.pathComponents.count - $0.pathComponents.count < url.pathComponents.count - $1.pathComponents.count })
            else { continue }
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
        generation = UUID()
        for task in pending.values { task.cancel() }
        pending.removeAll()
        index.prune(keeping: [])
    }

    public func indexFile(_ file: CatalogFile, config: KondoConfig, engine: any DecisionEngine) async throws {
        guard entries[file.id]?.revision == file.revision,
              index.profiles[file.revision] == nil, DocumentRevision(file.url) == file.revision,
              roots.contains(where: {
                  Self.canonical(file.url.deletingLastPathComponent()).pathComponents.starts(with: $0.pathComponents)
              })
        else { return }
        try Task.checkCancellation()
        let evidence = await Self.extract(file.url, config: config)
        try Task.checkCancellation()
        _ = try await classify(url: file.url, revision: file.revision, evidence: evidence, config: config, engine: engine)
    }

    private static func extract(_ url: URL, config: KondoConfig) async -> ExtractedEvidence {
        FileExtractor.extract(from: url, maxTextChars: config.maxTextChars, maxImageEdge: config.maxImageEdge)
    }

    private static func contentHash(_ evidence: ExtractedEvidence) -> Data {
        var digest = SHA256()
        digest.update(data: Data(evidence.renderStateText().utf8))
        if let image = evidence.imageDataURL { digest.update(data: Data(image.utf8)) }
        return Data(digest.finalize())
    }

    /// Fills vectors for profiles created while the embedding model was still downloading.
    /// Uses the saved classification rather than asking d1 again.
    @discardableResult
    public func indexMissingSemanticEmbeddings(config: KondoConfig, limit: Int? = nil) async -> Int {
        guard let semanticEmbedder, semanticEmbedder.isModelReady else { return 0 }
        if !loaded { rebuild() }
        let currentGeneration = generation
        var completed = 0
        for file in entries.values.sorted(by: { $0.modified > $1.modified }) {
            if Task.isCancelled { break }
            if let limit, completed >= limit { break }
            index.restore(file.revision)
            guard generation == currentGeneration,
                  let saved = index.profiles[file.revision],
                  saved.semanticEmbedding == nil,
                  saved.allowsSemanticEmbedding,
                  DocumentRevision(file.url) == file.revision else { continue }
            let evidence = await Self.extract(file.url, config: config)
            guard generation == currentGeneration else { break }
            // Renames change the saved evidence hash, but an unreadable file must not
            // turn a rich profile into a permanent filename-only vector.
            let extractionMatchesProfile = Self.contentHash(evidence) == saved.contentHash
            let extractionHasEvidence = !evidence.textPreview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || evidence.imageDataURL != nil
            let fileIsReadable = FileManager.default.isReadableFile(atPath: file.url.path)
            guard extractionMatchesProfile || extractionHasEvidence || fileIsReadable else { continue }
            do {
                let embedding = try await semanticEmbedder.embedDocument(
                    fileName: evidence.fileName,
                    text: evidence.textPreview
                )
                guard generation == currentGeneration else { break }
                var updated = saved
                updated.storeSemanticEmbedding(embedding)
                do {
                    try index.store(updated, revision: file.revision)
                } catch {
                    index.profiles[file.revision] = updated
                    Self.logger.error("Document index write failed. Using in-memory semantic embedding.")
                }
                completed += 1
            } catch is CancellationError {
                break
            } catch {
                Self.logger.warning("Semantic backfill skipped for \(file.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return completed
    }

    func classify(url: URL, revision: DocumentRevision, evidence: ExtractedEvidence,
                  config: KondoConfig, engine: any DecisionEngine) async throws -> SystemOneResponse {
        let currentGeneration = generation
        let hash = Self.contentHash(evidence)
        index.restore(revision)
        if let saved = index.profiles[revision], saved.contentHash == hash {
            if saved.semanticEmbedding == nil, saved.allowsSemanticEmbedding,
               let semanticEmbedder, semanticEmbedder.isModelReady {
                do {
                    let embedding = try await semanticEmbedder.embedDocument(
                        fileName: evidence.fileName,
                        text: evidence.textPreview
                    )
                    var updated = saved
                    updated.storeSemanticEmbedding(embedding)
                    guard generation == currentGeneration else { throw CancellationError() }
                    do { try index.store(updated, revision: revision) }
                    catch { index.profiles[revision] = updated }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    Self.logger.warning("Semantic indexing skipped for \(evidence.fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
            return saved.response
        }
        if let task = pending[revision] { return try await task.value }
        let task = Task {
            let response = try await FileOrganizer.classify(evidence, config: config, engine: engine)
            try Task.checkCancellation()
            guard generation == currentGeneration, DocumentRevision(url) == revision else { throw CancellationError() }
            guard response.answers["category"]?.choice != nil else { return response }
            var profile = DocumentProfile(response: response, text: evidence.textPreview, config: config, contentHash: hash)
            if profile.allowsSemanticEmbedding, let semanticEmbedder, semanticEmbedder.isModelReady {
                do {
                    let embedding = try await semanticEmbedder.embedDocument(
                        fileName: evidence.fileName,
                        text: evidence.textPreview
                    )
                    profile.storeSemanticEmbedding(embedding)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    Self.logger.warning("Semantic indexing skipped for \(evidence.fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
            try Task.checkCancellation()
            guard generation == currentGeneration, DocumentRevision(url) == revision else { throw CancellationError() }
            do { try index.store(profile, revision: revision) }
            catch {
                index.profiles[revision] = profile
                Self.logger.error("Document index write failed. Using in-memory results.")
            }
            return response
        }
        pending[revision] = task
        defer { if generation == currentGeneration { pending[revision] = nil } }
        return try await task.value
    }
}
