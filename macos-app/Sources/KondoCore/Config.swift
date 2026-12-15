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
        case .tags: "New files get Finder tags and stay in place."
        case .folders: "New files move into category folders without Finder tags."
        case .both: "New files get Finder tags and move into category folders."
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

    public static let defaultCategories: [CategorySpec] = [
        CategorySpec(
            id: "resumes",
            displayName: "Resumes",
            description: "Resumes, CVs, cover letters, job descriptions, and interview presentations or portfolios",
            tagColor: .blue,
            allowRename: false
        ),
        CategorySpec(
            id: "books_papers",
            displayName: "Books & Papers",
            description: "Ebooks (.epub, .azw3, .mobi), novels, textbooks, and academic research papers",
            tagColor: .blue,
            allowRename: false
        ),
        CategorySpec(
            id: "photos",
            displayName: "Photos",
            description: "Camera photos, JPEG/HEIC pictures, portraits, pets, landscapes, travel, or food (not screenshots or ID/insurance cards)",
            tagColor: .purple,
            allowRename: false
        ),
        CategorySpec(
            id: "screenshots",
            displayName: "Screenshots",
            description: "OS screenshots, screen captures, terminal/IDE/browser/app UI captures",
            tagColor: .gray,
            allowRename: false
        ),
        CategorySpec(
            id: "design_assets",
            displayName: "Design & Assets",
            description: "Vector graphics (.svg), icons, logos, diagrams, UI design assets, and fonts",
            tagColor: .purple,
            allowRename: false
        ),
        CategorySpec(
            id: "media_recordings",
            displayName: "Media & Recordings",
            description: "Video files (.mp4, .mov), audio recordings (.m4a, .mp3, .wav), Zoom/Loom recordings, and subtitle/transcript files (.vtt, .srt)",
            tagColor: .orange,
            allowRename: false
        ),
        CategorySpec(
            id: "receipts",
            displayName: "Receipts & Bills",
            description: "Purchase receipts, invoices, utility bills, order confirmations, and payment summaries",
            tagColor: .green,
            allowRename: false
        ),
        CategorySpec(
            id: "finance_tax",
            displayName: "Finance & Legal",
            description: "Tax forms (W-2, W-9, 1099), bank or wire details, pay stubs, contracts, legal agreements, and health or auto insurance cards/policies",
            tagColor: .red,
            allowRename: false
        ),
        CategorySpec(
            id: "dev_config",
            displayName: "Dev & Config",
            description: "Credentials, OAuth/API client configs (.plist), Apple provisioning profiles (.provisionprofile), recovery keys/codes, certificates, and .env config files",
            tagColor: .orange,
            allowRename: false
        ),
        CategorySpec(
            id: "dev_docs",
            displayName: "Dev Docs & Specs",
            description: "Technical documentation, Markdown docs/specs (.md), AI skill files (SKILL.md), llms.txt/llms-full.md, and saved API docs (.html)",
            tagColor: .blue,
            allowRename: false
        ),
        CategorySpec(
            id: "data_datasets",
            displayName: "Data & Datasets",
            description: "Structured data files: CSV spreadsheets, JSON/JSONL datasets, evaluation logs, fixtures, and tabular exports",
            tagColor: .green,
            allowRename: false
        ),
        CategorySpec(
            id: "calendar_travel",
            displayName: "Calendar & Travel",
            description: "Calendar invites (.ics), appointment files, flight schedules, itineraries, and boarding passes",
            tagColor: .yellow,
            allowRename: false
        ),
        CategorySpec(
            id: "documents",
            displayName: "Documents",
            description: "General business documents, slide decks, strategy presentations, memos, manuals, and administrative forms not matching specific categories above",
            tagColor: .gray,
            allowRename: false
        ),
        CategorySpec(
            id: "archives",
            displayName: "Archives",
            description: "Compressed archives (.zip, .tar, .gz, .7z), source repo zips, and data export bundles",
            tagColor: .gray,
            allowRename: false
        ),
        CategorySpec(
            id: "installers",
            displayName: "Installers",
            description: "Application installers, macOS disk images (.dmg, .pkg), ISO disk images (.iso), and executables (.exe, .msi)",
            tagColor: .none,
            allowRename: false
        ),
        CategorySpec(
            id: "other",
            displayName: "Review",
            description: "Unclassifiable or miscellaneous files that do not fit any specific category above",
            tagColor: .yellow,
            allowRename: false
        ),
    ]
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

public struct WorkspaceSettings: Codable, Equatable, Sendable {
    public var includeDesktop = true
    public var includeAirDropDownloads = true
    public var workingFolderPaths: [String] = []
    public var lifecycleEnabled = false

    public init() {}
}

public struct KondoConfig: Codable, Equatable, Sendable {
    public var workspace: WorkspaceSettings?
    public var workspaceSettings: WorkspaceSettings {
        get { workspace ?? WorkspaceSettings() }
        set { workspace = newValue }
    }

    public var captureDirectoryURLs: [URL] {
        var urls = [watchDirectoryURL]
        if workspaceSettings.includeDesktop {
            urls.append(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true))
        }
        if workspaceSettings.includeAirDropDownloads {
            urls.append(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads", isDirectory: true))
        }
        urls += workspaceSettings.workingFolderPaths.map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
        }
        var seen = Set<String>()
        return urls.map(\.standardizedFileURL).filter {
            seen.insert($0.resolvingSymlinksInPath().path).inserted
        }
    }

    public var watchDirectoryPath: String
    public var mode: OrganizationMode
    public var confidenceThreshold: Double
    public var tagThreshold: Double
    public var maxTags: Int
    public var renameInTagMode: Bool
    public var tagSensitive: Bool
    public var tagActions: Bool
    public var sensitiveThreshold: Double
    public var gracePeriodSeconds: Double
    public var stabilizeSeconds: Double
    public var maxTextChars: Int
    public var maxImageEdge: Int
    public var moveReview: Bool
    public var uploadHelperEnabled: Bool
    public var autoFilterOpenPanel: Bool
    public var uploadFilteringEnabled: Bool { uploadHelperEnabled && autoFilterOpenPanel }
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
        maxTags: Int = 1,
        renameInTagMode: Bool = false,
        tagSensitive: Bool = true,
        tagActions: Bool = false,
        sensitiveThreshold: Double = 0.70,
        gracePeriodSeconds: Double = 15.0,
        stabilizeSeconds: Double = 2.0,
        maxTextChars: Int = 3500,
        maxImageEdge: Int = 768,
        moveReview: Bool = false,
        uploadHelperEnabled: Bool = true,
        autoFilterOpenPanel: Bool = true,
        autoSearchOpenPanel: Bool = true,
        showMenuBarIcon: Bool = true,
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
        self.tagActions = tagActions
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

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = KondoConfig()
        workspace = try container.decodeIfPresent(WorkspaceSettings.self, forKey: .workspace)
        watchDirectoryPath = try container.decodeIfPresent(String.self, forKey: .watchDirectoryPath) ?? defaults.watchDirectoryPath
        mode = try container.decodeIfPresent(OrganizationMode.self, forKey: .mode) ?? defaults.mode
        confidenceThreshold = try container.decodeIfPresent(Double.self, forKey: .confidenceThreshold) ?? defaults.confidenceThreshold
        tagThreshold = try container.decodeIfPresent(Double.self, forKey: .tagThreshold) ?? defaults.tagThreshold
        maxTags = try container.decodeIfPresent(Int.self, forKey: .maxTags) ?? defaults.maxTags
        renameInTagMode = try container.decodeIfPresent(Bool.self, forKey: .renameInTagMode) ?? defaults.renameInTagMode
        tagSensitive = try container.decodeIfPresent(Bool.self, forKey: .tagSensitive) ?? defaults.tagSensitive
        tagActions = try container.decodeIfPresent(Bool.self, forKey: .tagActions) ?? defaults.tagActions
        sensitiveThreshold = try container.decodeIfPresent(Double.self, forKey: .sensitiveThreshold) ?? defaults.sensitiveThreshold
        gracePeriodSeconds = try container.decodeIfPresent(Double.self, forKey: .gracePeriodSeconds) ?? defaults.gracePeriodSeconds
        stabilizeSeconds = try container.decodeIfPresent(Double.self, forKey: .stabilizeSeconds) ?? defaults.stabilizeSeconds
        maxTextChars = try container.decodeIfPresent(Int.self, forKey: .maxTextChars) ?? defaults.maxTextChars
        maxImageEdge = try container.decodeIfPresent(Int.self, forKey: .maxImageEdge) ?? defaults.maxImageEdge
        moveReview = try container.decodeIfPresent(Bool.self, forKey: .moveReview) ?? defaults.moveReview
        uploadHelperEnabled = try container.decodeIfPresent(Bool.self, forKey: .uploadHelperEnabled) ?? defaults.uploadHelperEnabled
        autoFilterOpenPanel = try container.decodeIfPresent(Bool.self, forKey: .autoFilterOpenPanel) ?? defaults.autoFilterOpenPanel
        autoSearchOpenPanel = try container.decodeIfPresent(Bool.self, forKey: .autoSearchOpenPanel) ?? defaults.autoSearchOpenPanel
        showMenuBarIcon = try container.decodeIfPresent(Bool.self, forKey: .showMenuBarIcon) ?? defaults.showMenuBarIcon
        launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin
        onboardingCompleted = try container.decodeIfPresent(Bool.self, forKey: .onboardingCompleted) ?? defaults.onboardingCompleted
        categories = try container.decodeIfPresent([CategorySpec].self, forKey: .categories) ?? defaults.categories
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
        Dictionary(categories.map { ($0.id, $0.description) }, uniquingKeysWith: { first, _ in first })
    }

    public var labelCriteria: [String: String] {
        categoryCriteria.filter { $0.key != "other" }
    }

    public var tagColorsMap: [String: TagColor] {
        var map: [String: TagColor] = [:]
        for cat in categories where cat.tagColor != .none {
            map[cat.displayName] = cat.tagColor
        }
        if map["Sensitive"] == nil {
            map["Sensitive"] = .red
        }
        for obligation in ActionObligation.allCases where map[obligation.displayName] == nil {
            map[obligation.displayName] = obligation.tagColor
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
            var config = try decoder.decode(KondoConfig.self, from: data)
            let defaults = KondoConfig()
            if config.maxTags < 0 { config.maxTags = defaults.maxTags }
            if !(0...86400).contains(config.gracePeriodSeconds) { config.gracePeriodSeconds = defaults.gracePeriodSeconds }
            if !(0...86400).contains(config.stabilizeSeconds) { config.stabilizeSeconds = defaults.stabilizeSeconds }
            return config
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
