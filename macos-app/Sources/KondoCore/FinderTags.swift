import Darwin
import Foundation

public enum FinderTags {
    public static let xattrKey = "com.apple.metadata:_kMDItemUserTags"

    public static func readRawEntries(at url: URL) -> [String] {
        let path = url.path
        let size = getxattr(path, xattrKey, nil, 0, 0, 0)
        guard size > 0 else { return [] }

        var buffer = Data(count: size)
        let readCount = buffer.withUnsafeMutableBytes { rawBuf -> ssize_t in
            guard let base = rawBuf.baseAddress else { return -1 }
            return getxattr(path, xattrKey, base, size, 0, 0)
        }
        guard readCount > 0 else { return [] }

        do {
            let plist = try PropertyListSerialization.propertyList(from: buffer, options: [], format: nil)
            return (plist as? [String]) ?? []
        } catch {
            return []
        }
    }

    public static func readTagNames(at url: URL) -> [String] {
        readRawEntries(at: url).compactMap { entry in
            let name = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    public static func writeRawEntries(_ entries: [String], to url: URL) throws {
        let path = url.path
        if entries.isEmpty {
            let rc = removexattr(path, xattrKey, 0)
            if rc != 0 && errno != ENOATTR && errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return
        }

        let data = try PropertyListSerialization.data(
            fromPropertyList: entries,
            format: .binary,
            options: 0
        )
        let rc = data.withUnsafeBytes { rawBuf -> Int32 in
            guard let base = rawBuf.baseAddress else { return -1 }
            return setxattr(path, xattrKey, base, data.count, 0, 0)
        }
        if rc != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    @discardableResult
    public static func applyTags(
        _ tags: [String],
        to url: URL,
        colors: [String: TagColor] = [:],
        merge: Bool = true
    ) throws -> [String] {
        var existingEntries: [String] = merge ? readRawEntries(at: url) : []
        var existingNames = Set(existingEntries.compactMap { entry -> String? in
            let name = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed.lowercased()
        })

        for rawTag in tags {
            let cleaned = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let lower = cleaned.lowercased()
            if existingNames.contains(lower) {
                continue
            }
            existingNames.insert(lower)
            let colorIndex = (colors[cleaned] ?? .none).finderIndex
            if colorIndex > 0 {
                existingEntries.append("\(cleaned)\n\(colorIndex)")
            } else {
                existingEntries.append(cleaned)
            }
        }

        try writeRawEntries(existingEntries, to: url)
        return existingEntries
    }

    @discardableResult
    public static func removeTags(_ tags: [String], from url: URL) throws -> [String] {
        let toRemove = Set(
            tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        let existingEntries = readRawEntries(at: url)
        guard !toRemove.isEmpty, !existingEntries.isEmpty else { return existingEntries }

        let remaining = existingEntries.filter { entry in
            let name = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            return !toRemove.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        if remaining.count != existingEntries.count {
            try writeRawEntries(remaining, to: url)
        }
        return remaining
    }

    public static func restoreRawEntries(_ previousEntries: [String], to url: URL) throws {
        try writeRawEntries(previousEntries, to: url)
    }

    public static func buildSavedSearchData(tag: String, scopeURL: URL) throws -> Data {
        let escapedTag = tag.replacingOccurrences(of: "\"", with: "\\\"")
        let rawQuery = "(kMDItemUserTags == \"\(escapedTag)\"cd)"
        let resolvedScope = scopeURL.standardizedFileURL.path

        let plist: [String: Any] = [
            "CompatibleVersion": 1,
            "RawQuery": rawQuery,
            "RawQueryDict": [
                "FinderFilesOnly": true,
                "RawQuery": rawQuery,
                "SearchScopes": [resolvedScope],
                "UserFilesOnly": true,
            ],
            "SearchCriteria": [
                "CurrentFolderPath": [resolvedScope],
                "FXScopeArrayOfPaths": [resolvedScope],
            ],
        ]

        return try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
    }

    @discardableResult
    public static func createSmartFolders(
        for tags: [String],
        scopeURL: URL,
        destinationURL: URL
    ) throws -> [URL] {
        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
        var created: [URL] = []
        for tag in tags {
            let cleaned = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let safeName = cleaned.replacingOccurrences(of: "/", with: "-")
            let target = destinationURL.appendingPathComponent("Downloads - \(safeName).savedSearch")
            let data = try buildSavedSearchData(tag: cleaned, scopeURL: scopeURL)
            try data.write(to: target, options: .atomic)
            created.append(target)
        }
        return created
    }

    public static func buildMultiCriteriaSavedSearchData(
        tags: [String] = [],
        keywords: [String] = [],
        fileNames: [String] = [],
        scopeURLs: [URL]
    ) throws -> Data {
        var clauses: [String] = []
        for tag in tags {
            let cleaned = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let escaped = cleaned.replacingOccurrences(of: "\"", with: "\\\"")
            clauses.append("(kMDItemUserTags == \"\(escaped)\"cd)")
        }
        for kw in keywords {
            let cleaned = kw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let escaped = cleaned.replacingOccurrences(of: "\"", with: "\\\"")
            clauses.append("(kMDItemKeywords == \"\(escaped)\"cd)")
        }
        for name in fileNames {
            let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let escaped = cleaned.replacingOccurrences(of: "\"", with: "\\\"")
            clauses.append("(kMDItemFSName == \"\(escaped)\"cd)")
        }

        let rawQuery = clauses.isEmpty ? "(kMDItemFSName == \"*\")" : "(\(clauses.joined(separator: " || ")))"
        let scopes = scopeURLs.map { $0.standardizedFileURL.path }

        let plist: [String: Any] = [
            "CompatibleVersion": 1,
            "RawQuery": rawQuery,
            "RawQueryDict": [
                "FinderFilesOnly": true,
                "RawQuery": rawQuery,
                "SearchScopes": scopes,
                "UserFilesOnly": true,
            ],
            "SearchCriteria": [
                "CurrentFolderPath": scopes,
                "FXScopeArrayOfPaths": scopes,
            ],
        ]

        return try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
    }

    public static func writeDynamicSavedSearch(
        to destinationURL: URL,
        tags: [String] = [],
        keywords: [String] = [],
        fileNames: [String] = [],
        scopeURLs: [URL]
    ) throws {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try buildMultiCriteriaSavedSearchData(
            tags: tags,
            keywords: keywords,
            fileNames: fileNames,
            scopeURLs: scopeURLs
        )
        try data.write(to: destinationURL, options: .atomic)
    }
}

public enum SpotlightKeywords {
    public static let xattrKey = "com.apple.metadata:kMDItemKeywords"

    public static func readKeywords(at url: URL) -> [String] {
        let path = url.path
        let size = getxattr(path, xattrKey, nil, 0, 0, 0)
        guard size > 0 else { return [] }

        var buffer = Data(count: size)
        let readCount = buffer.withUnsafeMutableBytes { rawBuf -> ssize_t in
            guard let base = rawBuf.baseAddress else { return -1 }
            return getxattr(path, xattrKey, base, size, 0, 0)
        }
        guard readCount > 0 else { return [] }

        do {
            let plist = try PropertyListSerialization.propertyList(from: buffer, options: [], format: nil)
            return (plist as? [String]) ?? []
        } catch {
            return []
        }
    }

    public static func writeKeywords(_ keywords: [String], to url: URL) throws {
        let path = url.path
        if keywords.isEmpty {
            let rc = removexattr(path, xattrKey, 0)
            if rc != 0 && errno != ENOATTR && errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return
        }

        let data = try PropertyListSerialization.data(
            fromPropertyList: keywords,
            format: .binary,
            options: 0
        )
        let rc = data.withUnsafeBytes { rawBuf -> Int32 in
            guard let base = rawBuf.baseAddress else { return -1 }
            return setxattr(path, xattrKey, base, data.count, 0, 0)
        }
        if rc != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    @discardableResult
    public static func applyKeywords(
        _ keywords: [String],
        to url: URL,
        merge: Bool = true
    ) throws -> [String] {
        var existing: [String] = merge ? readKeywords(at: url) : []
        var seen = Set(existing.map { $0.lowercased() })

        for kw in keywords {
            let cleaned = kw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let lower = cleaned.lowercased()
            if !seen.contains(lower) {
                seen.insert(lower)
                existing.append(cleaned)
            }
        }

        try writeKeywords(existing, to: url)
        return existing
    }
}
