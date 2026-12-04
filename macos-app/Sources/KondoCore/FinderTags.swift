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
}
