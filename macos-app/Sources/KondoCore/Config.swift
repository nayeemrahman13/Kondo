import Foundation

public enum OrganizationMode: String, Codable, CaseIterable, Sendable {
    case tags
    case folders
    case both

    public var displayName: String {
        switch self {
        case .tags: "Finder Tags Only (Recommended)"
        case .folders: "Subfolders Only"
        case .both: "Tags + Subfolders"
        }
    }

    public var subtitle: String {
        switch self {
        case .tags: "Keeps ~/Downloads flat and applies colored Finder tags."
        case .folders: "Moves files into category subfolders inside ~/Downloads."
        case .both: "Applies colored Finder tags and moves files into subfolders."
        }
    }
}

public enum TagColor: String, Codable, CaseIterable, Sendable {
    case none
    case gray
    case green
    case purple
    case blue
    case yellow
    case red
    case orange

    /// macOS `_kMDItemUserTags` numeric color index (0...7).
    public var finderIndex: Int {
        switch self {
        case .none: 0
        case .gray: 1
        case .green: 2
        case .purple: 3
        case .blue: 4
        case .yellow: 5
        case .red: 6
        case .orange: 7
        }
    }

    public init(finderIndex: Int) {
        switch finderIndex {
        case 1: self = .gray
        case 2: self = .green
        case 3: self = .purple
        case 4: self = .blue
        case 5: self = .yellow
        case 6: self = .red
        case 7: self = .orange
        default: self = .none
        }
    }
}

public struct CategorySpec: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var displayName: String
    public var description: String
    public var tagColor: TagColor
    public var allowRename: Bool

    public init(
        id: String,
        displayName: String,
        description: String,
        tagColor: TagColor = .none,
        allowRename: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.description = description
        self.tagColor = tagColor
        self.allowRename = allowRename
    }

    private struct SharedCategoryRecord: Decodable {
        let id: String
        let dirName: String
        let description: String
        let tagColor: TagColor

        enum CodingKeys: String, CodingKey {
            case id
            case dirName = "dir_name"
            case description
            case tagColor = "tag_color"
        }
    }

    public static let categoriesResourceURL: URL? = Bundle.module.url(
        forResource: "categories",
        withExtension: "json"
    )

    public static let defaultCategories: [CategorySpec] = loadDefaultCategories()

    private static func loadDefaultCategories() -> [CategorySpec] {
        guard let url = categoriesResourceURL else {
            preconditionFailure("Missing bundled categories.json resource in KondoCore")
        }
        do {
            let data = try Data(contentsOf: url)
            let records = try JSONDecoder().decode([SharedCategoryRecord].self, from: data)
            return records.map {
                CategorySpec(
                    id: $0.id,
                    displayName: $0.dirName,
                    description: $0.description,
                    tagColor: $0.tagColor,
                    allowRename: false
                )
            }
        } catch {
            preconditionFailure("Failed to decode bundled categories.json: \(error)")
        }
    }
}

public enum FileExtensionSets {
    public static let temporary: Set<String> = [
        "crdownload", "part", "download", "tmp", "opdownload", "filepart",
    ]
    public static let installers: Set<String> = [
        "dmg", "pkg", "msi", "exe", "appimage", "iso",
    ]
    public static let images: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "bmp", "tiff", "tif",
    ]
    public static let text: Set<String> = [
        "txt", "md", "csv", "json", "jsonl", "yaml", "yml", "xml", "html", "htm",
        "log", "py", "js", "ts", "tsx", "jsx", "swift", "sh", "sql", "ics", "vtt",
        "srt", "svg", "toml", "ini", "cfg", "env", "plist", "rtf",
    ]
    public static let archives: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z",
    ]
    public static let ebooks: Set<String> = [
        "epub", "azw3", "mobi",
    ]
    public static let media: Set<String> = [
        "mp4", "mov", "mkv", "webm", "m4a", "mp3", "wav", "aac", "flac",
    ]
    public static let provisioningProfiles: Set<String> = [
        "provisionprofile", "mobileprovision",
    ]
}

public struct KondoConfig: Codable, Equatable, Sendable {
    public var watchDirectoryPath: String
    public var mode: OrganizationMode
    public var confidenceThreshold: Double
    public var tagThreshold: Double
    public var maxTags: Int
    public var renameInTagMode: Bool
    public var tagSensitive: Bool
    public var sensitiveThreshold: Double
    public var gracePeriodSeconds: Double
    public var stabilizeSeconds: Double
    public var maxTextChars: Int
    public var maxImageEdge: Int
    public var moveReview: Bool
    public var uploadHelperEnabled: Bool
    public var autoFilterOpenPanel: Bool
    public var autoSearchOpenPanel: Bool
    public var showMenuBarIcon: Bool
    public var launchAtLogin: Bool
    public var onboardingCompleted: Bool
    public var categories: [CategorySpec]

    public init(
        watchDirectoryPath: String = (NSHomeDirectory() as NSString).appendingPathComponent("Downloads"),
        mode: OrganizationMode = .tags,
        confidenceThreshold: Double = 0.75,
        tagThreshold: Double = 0.55,
        maxTags: Int = 3,
        renameInTagMode: Bool = false,
        tagSensitive: Bool = true,
        sensitiveThreshold: Double = 0.70,
        gracePeriodSeconds: Double = 15.0,
        stabilizeSeconds: Double = 2.0,
        maxTextChars: Int = 3500,
        maxImageEdge: Int = 768,
        moveReview: Bool = false,
        uploadHelperEnabled: Bool = true,
        autoFilterOpenPanel: Bool = true,
        autoSearchOpenPanel: Bool = true,
        showMenuBarIcon: Bool = false,
        launchAtLogin: Bool = false,
        onboardingCompleted: Bool = false,
        categories: [CategorySpec] = CategorySpec.defaultCategories
    ) {
        self.watchDirectoryPath = watchDirectoryPath
        self.mode = mode
        self.confidenceThreshold = confidenceThreshold
        self.tagThreshold = tagThreshold
        self.maxTags = maxTags
        self.renameInTagMode = renameInTagMode
        self.tagSensitive = tagSensitive
        self.sensitiveThreshold = sensitiveThreshold
        self.gracePeriodSeconds = gracePeriodSeconds
        self.stabilizeSeconds = stabilizeSeconds
        self.maxTextChars = maxTextChars
        self.maxImageEdge = maxImageEdge
        self.moveReview = moveReview
        self.uploadHelperEnabled = uploadHelperEnabled
        self.autoFilterOpenPanel = autoFilterOpenPanel
        self.autoSearchOpenPanel = autoSearchOpenPanel
        self.showMenuBarIcon = showMenuBarIcon
        self.launchAtLogin = launchAtLogin
        self.onboardingCompleted = onboardingCompleted
        self.categories = categories
    }

    public var watchDirectoryURL: URL {
        URL(fileURLWithPath: (watchDirectoryPath as NSString).expandingTildeInPath, isDirectory: true)
            .standardizedFileURL
    }

    public func category(for id: String) -> CategorySpec {
        if let found = categories.first(where: { $0.id == id }) {
            return found
        }
        if let other = categories.first(where: { $0.id == "other" }) {
            return other
        }
        return categories.last ?? CategorySpec(
            id: "other",
            displayName: "Review",
            description: "Miscellaneous files",
            tagColor: .yellow,
            allowRename: false
        )
    }

    public var managedDirectoryNames: Set<String> {
        Set(categories.map(\.displayName))
    }

    public var categoryCriteria: [String: String] {
        Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.description) })
    }

    public var labelCriteria: [String: String] {
        Dictionary(uniqueKeysWithValues: categories.filter { $0.id != "other" }.map { ($0.id, $0.description) })
    }

    public var tagColorsMap: [String: TagColor] {
        var map: [String: TagColor] = [:]
        for cat in categories where cat.tagColor != .none {
            map[cat.displayName] = cat.tagColor
        }
        if map["Sensitive"] == nil {
            map["Sensitive"] = .red
        }
        return map
    }
}

public enum KondoPaths {
    public static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Kondo", isDirectory: true)
    }

    public static var configURL: URL {
        appSupportDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    public static var modelsDirectory: URL {
        appSupportDirectory.appendingPathComponent("models", isDirectory: true)
    }

    public static var ledgerDatabaseURL: URL {
        appSupportDirectory.appendingPathComponent("kondo.db", isDirectory: false)
    }
}

public struct ConfigStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL = KondoPaths.configURL) {
        self.fileURL = fileURL
    }

    public func load() -> KondoConfig {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return KondoConfig()
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            return try decoder.decode(KondoConfig.self, from: data)
        } catch {
            return KondoConfig()
        }
    }

    public func save(_ config: KondoConfig) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: fileURL, options: .atomic)
    }
}
