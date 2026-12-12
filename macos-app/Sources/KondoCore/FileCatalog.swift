import Foundation

/// Metadata only. No document contents or upload context are persisted.
public struct CatalogFile: Identifiable, Sendable, Equatable {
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

    public init(root: URL) {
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
        return Array(entries.values)
    }

    public func rebuild() {
        folders.removeAll()
        let result = Self.scan(root)
        entries = Dictionary(uniqueKeysWithValues: result.files.map { ($0.id, $0) })
        folders = result.directories
        loaded = result.success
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
        }
    }
}
