import Foundation

public struct UploadColumnBand: Equatable, Sendable {
    public let minX: Double
    public let maxX: Double

    public init(minX: Double, maxX: Double) {
        self.minX = minX
        self.maxX = maxX
    }
}

public struct UploadContext: Codable, Equatable, Sendable {
    public var buttonLabel: String
    public var windowTitle: String
    public var appName: String
    public var nearbyText: String
    public var pageURL: String
    public var allowedExtensions: [String]
    public var conversationText: String

    // Ignore incidental format mentions in instructions or page titles.
    public static func requiredExtensions(in prompt: String) -> [String] {
        let pattern = #"(?im)\b(?:accepted (?:file )?(?:types|formats)|supported (?:file )?(?:types|formats)|allowed (?:file )?(?:types|formats))\s*:\s*([^\n;]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: prompt, range: NSRange(prompt.startIndex..., in: prompt)),
              let range = Range(match.range(at: 1), in: prompt) else { return [] }
        let supported: Set<String> = ["pdf", "jpg", "jpeg", "png", "webp", "heic", "doc", "docx", "txt",
                                      "rtf", "csv", "xls", "xlsx", "svg", "gif", "mov", "mp4", "zip"]
        let words = prompt[range].lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { !["or", "and"].contains($0) }
        guard !words.isEmpty, words.allSatisfy(supported.contains) else { return [] }
        var result = Set(words)
        if !result.isDisjoint(with: ["jpg", "jpeg"]) { result.formUnion(["jpg", "jpeg"]) }
        return result.sorted()
    }

    public init(
        buttonLabel: String = "",
        windowTitle: String = "",
        appName: String = "",
        nearbyText: String = "",
        pageURL: String = "",
        allowedExtensions: [String] = [],
        conversationText: String = ""
    ) {
        self.buttonLabel = buttonLabel
        self.windowTitle = windowTitle
        self.appName = appName
        self.nearbyText = nearbyText
        self.pageURL = pageURL
        self.allowedExtensions = allowedExtensions
        self.conversationText = conversationText
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        buttonLabel = try container.decodeIfPresent(String.self, forKey: .buttonLabel) ?? ""
        windowTitle = try container.decodeIfPresent(String.self, forKey: .windowTitle) ?? ""
        appName = try container.decodeIfPresent(String.self, forKey: .appName) ?? ""
        nearbyText = try container.decodeIfPresent(String.self, forKey: .nearbyText) ?? ""
        pageURL = try container.decodeIfPresent(String.self, forKey: .pageURL) ?? ""
        allowedExtensions = try container.decodeIfPresent([String].self, forKey: .allowedExtensions) ?? []
        conversationText = try container.decodeIfPresent(String.self, forKey: .conversationText) ?? ""
    }

    private static let genericButtonTokens: Set<String> = [
        "attach", "attachment", "attachments", "upload", "file", "files",
        "choose", "select", "browse", "open", "add", "send", "share",
        "insert", "clip", "paperclip", "a", "an", "the", "your", "my",
        "from", "computer", "device", "local", "here", "more", "options",
        "new", "button", "icon",
    ]

    /// True when the clicked control is unlabeled or a generic file-attach button (e.g. "Attach a file", "Choose File").
    public var isGenericButtonLabel: Bool {
        let tokens = buttonLabel.lowercased()
            .split { !$0.isLetter }
            .map(String.init)
        return tokens.isEmpty || tokens.allSatisfy(Self.genericButtonTokens.contains)
    }

    private static let dedicatedJobURLHints: [String] = [
        "linkedin.com/jobs", "/careers", "/apply", "greenhouse", "lever.co",
        "ashbyhq", "myworkdayjobs", "workday", "smartrecruiters", "icims",
        "jobvite", "wellfound", "indeed.com",
    ]

    private static let ambiguousURLHints: [String] = [
        "linkedin.com", "mail.google.com", "outlook.live.com", "outlook.office.com",
        "mail.yahoo.com", "slack.com", "discord.com", "teams.microsoft.com",
        "web.whatsapp.com", "messenger.com", "web.telegram.org",
        "x.com/messages", "twitter.com/messages",
        "chatgpt.com", "chat.openai.com", "claude.ai", "gemini.google.com",
    ]

    private static let ambiguousAppHints: [String] = [
        "messages", "mail", "slack", "discord", "whatsapp", "telegram",
        "teams", "signal", "spark", "superhuman", "mimestream", "airmail", "zoom",
        "claude", "chatgpt",
    ]

    private static let ambiguousWindowHints: [String] = [
        "messaging | linkedin", "linkedin", "direct messages", "messages -", "inbox -",
    ]

    /// True for general-purpose messaging, email, social, and chat surfaces where incidental page/UI words are unreliable.
    public var isAmbiguousSurface: Bool {
        let lowerURL = pageURL.lowercased()
        if Self.dedicatedJobURLHints.contains(where: { lowerURL.contains($0) }) {
            return false
        }
        if !lowerURL.isEmpty, Self.ambiguousURLHints.contains(where: { lowerURL.contains($0) }) {
            return true
        }
        let lowerApp = appName.lowercased()
        if !lowerApp.isEmpty, Self.ambiguousAppHints.contains(where: { lowerApp.contains($0) }) {
            return true
        }
        let lowerTitle = windowTitle.lowercased()
        if !lowerTitle.isEmpty, Self.ambiguousWindowHints.contains(where: { lowerTitle.contains($0) }) {
            return true
        }
        return false
    }

    /// Returns the most recent suffix of `conversationText` (up to 700 chars), cleanly broken on whitespace/newline.
    public var recentConversationTail: String {
        let trimmed = conversationText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 700 else { return trimmed }
        let suffix = String(trimmed.suffix(700))
        if let nl = suffix.firstIndex(of: "\n") {
            let after = suffix[suffix.index(after: nl)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !after.isEmpty { return after }
        }
        if let sp = suffix.firstIndex(where: \.isWhitespace) {
            let after = suffix[suffix.index(after: sp)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !after.isEmpty { return after }
        }
        return suffix
    }

    /// Computes the horizontal screen band for collecting recent conversation text above a generic attach control.
    /// Locks tightly to a chat drawer/column (`260...950pt`) when not clicking a menu item, and widens for narrow `+`
    /// popover menus or full-window containers so messages extending across the thread are not clipped.
    public static func conversationColumnBand(
        anchorMinX: Double,
        sectionMinX: Double?,
        sectionWidth: Double?,
        clickedIsMenu: Bool
    ) -> UploadColumnBand {
        if !clickedIsMenu,
           let secMin = sectionMinX,
           let secWidth = sectionWidth,
           (260...950).contains(secWidth) {
            return UploadColumnBand(minX: secMin - 24, maxX: secMin + secWidth + 24)
        }
        return UploadColumnBand(minX: anchorMinX - 80, maxX: anchorMinX + 680)
    }

    private static let urlHintStopwords: Set<String> = [
        "http", "https", "www", "com", "org", "net", "edu", "gov", "app", "dev", "web",
        "html", "htm", "php", "jobs", "job", "careers", "career", "apply", "application",
        "applications", "boards", "board", "hire", "hiring", "greenhouse", "lever",
        "ashbyhq", "workday", "myworkdayjobs", "smartrecruiters", "icims", "jobvite",
        "wellfound", "indeed", "linkedin", "messaging", "thread", "feed", "view", "post",
        "posts", "form", "forms", "upload", "uploads", "files", "file", "portal", "login",
        "auth", "account", "settings", "profile", "edit", "new", "index", "home", "page",
        "search", "mail", "google", "outlook", "slack", "discord", "teams", "microsoft",
        "whatsapp", "chatgpt", "openai", "claude", "gemini", "api", "io", "co", "ai",
    ]

    /// Registrable domain (host) of the page that opened the panel, lowercased; empty when no URL was captured.
    /// Used as the key for per-site upload memory.
    public var uploadDomain: String {
        let trimmed = pageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let parsed = URL(string: trimmed.contains("://") ? trimmed : "https://\(trimmed)")
        return (parsed?.host ?? "").lowercased()
    }

    /// True when the page URL is a curated job-application surface (ATS hosts, /careers, /apply).
    /// These hosts are an allowlist, so a category match from them is trusted like a button match —
    /// unlike an incidental keyword in an arbitrary URL.
    public var isDedicatedJobSurface: Bool {
        let lowerURL = pageURL.lowercased()
        return !lowerURL.isEmpty && Self.dedicatedJobURLHints.contains { lowerURL.contains($0) }
    }

    /// Extracts meaningful company/slug tokens from `pageURL` host and path segments, dropping boilerplate and IDs.
    public var urlHintTokens: [String] {
        let trimmed = pageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let parsed = URL(string: trimmed.contains("://") ? trimmed : "https://\(trimmed)")
        let sourceParts: [String]
        if let parsed {
            sourceParts = [parsed.host ?? "", parsed.path]
        } else {
            let noQuery = trimmed.split(separator: "?", maxSplits: 1).first.map(String.init) ?? trimmed
            sourceParts = [noQuery]
        }
        var seen = Set<String>()
        var result: [String] = []
        for part in sourceParts {
            for raw in part.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                let token = String(raw)
                guard token.count >= 3,
                      token.contains(where: \.isLetter),
                      !Self.urlHintStopwords.contains(token),
                      seen.insert(token).inserted else {
                    continue
                }
                result.append(token)
            }
        }
        return result
    }
}

public struct MatchedFile: Codable, Identifiable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let tags: [String]
    public let modifiedTimestamp: Double
    public let matchScore: Double

    public init(
        path: String,
        name: String,
        tags: [String],
        modifiedTimestamp: Double,
        matchScore: Double
    ) {
        self.path = path
        self.name = name
        self.tags = tags
        self.modifiedTimestamp = modifiedTimestamp
        self.matchScore = matchScore
    }
}

public enum OpenPanelFilterStrategy: Equatable, Sendable {
    case focusedFiles([MatchedFile])
    case categoryTag(String)
}

/// Where a prediction's category came from. Rule confidences are assigned constants, not
/// calibrated probabilities, so filtering decisions gate on this provenance instead of a threshold.
public enum EvidenceOrigin: String, Codable, Sendable, Equatable {
    case button
    case nearby
    case conversation
    case url
    case window
    case extensions
    case requirement
    case model
}

public struct UploadPrediction: Codable, Equatable, Sendable {
    public let categoryIds: [String]
    public let tags: [String]
    public let displayLabel: String
    public let documentTypes: [DocumentType]
    public let spotlightKeywords: [String]
    public let confidence: Double
    public let source: String
    public let matchedFiles: [MatchedFile]
    public let latencyMs: Double
    public let evidenceOrigin: EvidenceOrigin?

    public init(
        categoryIds: [String],
        tags: [String],
        displayLabel: String? = nil,
        documentTypes: [DocumentType] = [],
        spotlightKeywords: [String] = [],
        confidence: Double,
        source: String,
        matchedFiles: [MatchedFile],
        latencyMs: Double = 0,
        evidenceOrigin: EvidenceOrigin? = nil
    ) {
        self.categoryIds = categoryIds
        self.tags = tags
        self.displayLabel = displayLabel ?? tags.first ?? ""
        self.documentTypes = documentTypes
        self.spotlightKeywords = spotlightKeywords
        self.confidence = confidence
        self.source = source
        self.matchedFiles = matchedFiles
        self.latencyMs = latencyMs
        self.evidenceOrigin = evidenceOrigin
    }

    private enum CodingKeys: String, CodingKey {
        case categoryIds, tags, displayLabel, documentTypes, spotlightKeywords
        case confidence, source, matchedFiles, latencyMs, evidenceOrigin
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        categoryIds = try container.decode([String].self, forKey: .categoryIds)
        tags = try container.decode([String].self, forKey: .tags)
        displayLabel = try container.decode(String.self, forKey: .displayLabel)
        documentTypes = try container.decode([DocumentType].self, forKey: .documentTypes)
        spotlightKeywords = try container.decode([String].self, forKey: .spotlightKeywords)
        confidence = try container.decode(Double.self, forKey: .confidence)
        source = try container.decode(String.self, forKey: .source)
        matchedFiles = try container.decode([MatchedFile].self, forKey: .matchedFiles)
        latencyMs = try container.decode(Double.self, forKey: .latencyMs)
        // Older records predate provenance tracking; treat them as unproven.
        evidenceOrigin = try container.decodeIfPresent(EvidenceOrigin.self, forKey: .evidenceOrigin)
    }

    /// Returns the clear top-scoring subset of matched files when context distinguishes them from the rest.
    /// Returns `nil` when all matches are tied or only 0–1 matches exist.
    public var focusedMatches: [MatchedFile]? {
        guard matchedFiles.count >= 2 else { return nil }
        let topScore = matchedFiles[0].matchScore
        let topTier = matchedFiles.filter { $0.matchScore >= topScore - 0.5 }
        guard topTier.count < matchedFiles.count else { return nil }
        let nextScore = matchedFiles[topTier.count].matchScore
        guard topScore - nextScore >= 2.0 else { return nil }
        return Array(topTier.prefix(3))
    }

    /// Returns the single watched/working root that contains every matched file, or `nil` if matches span multiple roots.
    public static func singleContainingRoot(for files: [MatchedFile], roots: [URL]) -> URL? {
        guard !files.isEmpty, !roots.isEmpty else { return nil }
        let canonicalFiles = files.map { file in
            let raw = file.path
            let resolved = URL(fileURLWithPath: raw).standardizedFileURL.resolvingSymlinksInPath().path
            return (raw: raw, resolved: resolved)
        }
        for root in roots {
            let rawRoot = root.standardizedFileURL.path
            let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath().path
            let rawPrefix = rawRoot.hasSuffix("/") ? rawRoot : rawRoot + "/"
            let resolvedPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
            let allInside = canonicalFiles.allSatisfy { f in
                f.raw.hasPrefix(rawPrefix) || f.resolved.hasPrefix(resolvedPrefix)
            }
            if allInside {
                return root
            }
        }
        return nil
    }

    /// Why a panel filter is withheld even though a prediction exists, so the decision is
    /// observable in logs and replayable against real dialogs instead of silently missing.
    public enum FilterSuppression: String, Sendable, Equatable {
        /// No label to show or nothing matched locally.
        case noEvidence
        case uncorroboratedContext
        /// A file that just arrived, plausibly the one being uploaded, would be hidden by the filter.
        case freshFileHidden
    }

    // Only a complete, unambiguous control label can authorize a panel write.
    // Page keywords, prior selections and model scores may rank suggestions only.
    private func explicitlyRequested(by context: UploadContext) -> Bool {
        let label = context.buttonLabel.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: #"^(upload|attach|select|choose|import|add) (?:your |a |an |my )?"#, with: "", options: .regularExpression)
        let category: String
        switch label {
        case "resume", "resume/cv", "cv", "cv/resume", "curriculum vitae", "cover letter": category = "resumes"
        case "photo", "photos", "passport photo", "profile photo", "profile picture", "headshot", "avatar", "image": category = "photos"
        case "receipt", "receipts", "invoice", "bill": category = "receipts"
        case "screenshot", "screenshots", "screen capture": category = "screenshots"
        case "logo", "brand logo": category = "design_assets"
        case "csv", "csv file": category = "data_datasets"
        case "w2", "w-2": return evidenceOrigin == .button && categoryIds == ["finance_tax"] && documentTypes == [.w2]
        case "proof of identity", "proof of address", "proof of income", "work authorization":
            guard let requirement = DocumentRequirementParser.parse(from: label) else { return false }
            return source == "requirement" && documentTypes == requirement.documentTypes
        default: return false
        }
        return categoryIds == [category] && evidenceOrigin == .button
    }

    public func suggestions(context: UploadContext, recentUploadPaths: [String], catalog: [CatalogFile] = []) -> [MatchedFile] {
        guard !context.buttonLabel.isEmpty, context.isGenericButtonLabel,
              Set(categoryIds).isDisjoint(with: ["finance_tax", "dev_config"]) else { return [] }
        let requested = UploadPredictor.hasMatchingRequest(context, categories: categoryIds)
        guard requested || !recentUploadPaths.isEmpty else { return [] }
        let candidates = matchedFiles.filter { requested || recentUploadPaths.contains($0.path) }
        let safe = candidates.filter { match in
            !match.tags.contains("Sensitive") && catalog.first { $0.id == match.path }?.profile?.sensitive != true
        }
        if !categoryIds.isEmpty { return Array(safe.prefix(3)) }
        guard context.recentConversationTail.isEmpty, !context.isAmbiguousSurface else { return [] }
        return recentUploadPaths.prefix(3).compactMap { path in
            guard let file = catalog.first(where: { $0.id == path }), file.profile?.sensitive != true,
                  !file.tags.contains("Sensitive"),
                  !DocumentType.infer(fileName: file.name).contains(where: { $0.parentCategoryId == "finance_tax" }),
                  context.allowedExtensions.isEmpty || context.allowedExtensions.contains(file.url.pathExtension.lowercased())
            else { return nil }
            return MatchedFile(path: path, name: file.name, tags: file.tags, modifiedTimestamp: file.modified.timeIntervalSince1970, matchScore: 0)
        }
    }

    public func filterSuppressionReason(
        context: UploadContext,
        config: KondoConfig,
        recentFiles: [MatchedFile] = []
    ) -> FilterSuppression? {
        guard !displayLabel.isEmpty, !matchedFiles.isEmpty else { return .noEvidence }
        guard explicitlyRequested(by: context) else { return .uncorroboratedContext }
        let strategy = proposedStrategy(context: context, config: config)
        return hidesPlausibleFreshFile(recentFiles: recentFiles, strategy: strategy) ? .freshFileHidden : nil
    }

    /// A fresh file the filter would hide. Only a file the predicted category could plausibly
    /// claim blocks the filter: a just-downloaded installer or unrelated media recording
    /// doesn't guard a resume upload, and a filename that names a different category
    /// doesn't either. Generic names ("document 1.pdf", "IMG_0432.jpg") still block,
    /// because they could be exactly the file being uploaded.
    private func hidesPlausibleFreshFile(recentFiles: [MatchedFile], strategy: OpenPanelFilterStrategy) -> Bool {
        let cutoff = Date().timeIntervalSince1970 - 600
        return recentFiles.contains { file in
            guard file.modifiedTimestamp >= cutoff else { return false }
            switch strategy {
            case .categoryTag(let tag) where file.tags.contains(tag): return false
            case .focusedFiles(let files) where files.contains(where: { $0.path == file.path }): return false
            default: break
            }
            let ext = (file.name as NSString).pathExtension.lowercased()
            if FileExtensionSets.installers.contains(ext) { return false }
            if FileExtensionSets.media.contains(ext), !categoryIds.contains("media_recordings") { return false }
            let inferred = DocumentType.infer(fileName: file.name)
            return inferred.isEmpty || inferred.contains { categoryIds.contains($0.parentCategoryId) }
        }
    }

    public func openPanelFilterStrategy(
        context: UploadContext,
        config: KondoConfig,
        recentFiles: [MatchedFile] = []
    ) -> OpenPanelFilterStrategy? {
        guard filterSuppressionReason(context: context, config: config, recentFiles: recentFiles) == nil else {
            return nil
        }
        return proposedStrategy(context: context, config: config)
    }

    private func proposedStrategy(context: UploadContext, config: KondoConfig) -> OpenPanelFilterStrategy {
        let strictTypes = source == "requirement" || documentTypes.contains { $0.parentCategoryId == "finance_tax" }
        let hasExtensionConstraint = !context.allowedExtensions.isEmpty
        let isFoldersMode = config.mode == .folders
        let noTaggedMatches = tags.isEmpty || matchedFiles.allSatisfy { file in
            !file.tags.contains(where: tags.contains)
        }
        if strictTypes || hasExtensionConstraint || isFoldersMode || noTaggedMatches {
            return .focusedFiles(matchedFiles)
        }
        if let firstTag = tags.first {
            return .categoryTag(firstTag)
        }
        return .focusedFiles(matchedFiles)
    }
}

public enum UploadPredictor {
    private struct RulePattern: Sendable {
        let categoryId: String
        let regex: String
    }

    private static let tier0Patterns: [RulePattern] = [
        RulePattern(
            categoryId: "resumes",
            regex: #"(\b(resume|resumes|cv|curriculum vitae|cover letter|job application|portfolio|work history|greenhouse|lever\.co|ashbyhq|myworkdayjobs|workday|smartrecruiters|icims|jobvite|wellfound|careers)\b|linkedin\.com/jobs|indeed\.com|/careers\b|/apply\b)"#
        ),
        RulePattern(
            categoryId: "receipts",
            regex: #"\b(receipt|receipts|invoice|invoices|expense|reimbursement|bill|bills|order confirmation)\b"#
        ),
        RulePattern(
            categoryId: "finance_tax",
            regex: #"\b(w-?2|w-?9|1099|1040|tax form|tax return|bank statement|pay stub|payslip|insurance card|policy|contract|agreement|wire details)\b"#
        ),
        RulePattern(
            categoryId: "photos",
            regex: #"\b(photo|photos|avatar|headshot|profile picture|selfie|portrait|camera roll|image)\b"#
        ),
        RulePattern(
            categoryId: "screenshots",
            regex: #"\b(screenshot|screenshots|screen capture|bug report|error capture|screengrab)\b"#
        ),
        RulePattern(
            categoryId: "design_assets",
            regex: #"\b(logo|icon|svg|vector|mockup|design asset|brand asset|diagram|font)\b"#
        ),
        RulePattern(
            categoryId: "media_recordings",
            regex: #"\b(video|audio|recording|screen recording|transcript|subtitles|vtt|srt|podcast|voice memo)\b"#
        ),
        RulePattern(
            categoryId: "data_datasets",
            regex: #"\b(csv|json|jsonl|dataset|spreadsheet|tsv|tabular|import data|data export)\b"#
        ),
        RulePattern(
            categoryId: "calendar_travel",
            regex: #"\b(boarding pass|itinerary|flight|calendar|ics|ticket|travel confirmation)\b"#
        ),
        RulePattern(
            categoryId: "dev_config",
            regex: #"\b(provisionprofile|provisioning profile|plist|certificate|pem|crt|kubeconfig|env file|recovery key|oauth)\b"#
        ),
        RulePattern(
            categoryId: "books_papers",
            regex: #"\b(ebook|epub|manuscript|research paper|preprint|arxiv|book)\b"#
        ),
        RulePattern(
            categoryId: "documents",
            regex: #"\b(document|documents|pdf|report|slide deck|presentation|memo|form)\b"#
        ),
    ]

    private enum Tier0Origin: Sendable, Equatable {
        case button
        case nearby
        case conversation
        case url
        case window
        case extensions

        var evidence: EvidenceOrigin {
            switch self {
            case .button: .button
            case .nearby: .nearby
            case .conversation: .conversation
            case .url: .url
            case .window: .window
            case .extensions: .extensions
            }
        }
    }

    private static func evidenceOrigin(for origin: Tier0Origin) -> EvidenceOrigin {
        origin.evidence
    }

    private struct Tier0Result: Sendable {
        let categoryIds: [String]
        let confidence: Double
        let origin: Tier0Origin
    }

    private static let siblingToolbarPatterns: [String] = [
        #"\b(?:attach|add|insert|upload|send)\s+(?:an?\s+)?(?:image|photo|picture|video|gif|emoji)\b(?!\s+(?:of|for|with)\b)"#,
        #"\b(?:profile\s+(?:photo|picture)|photo)\s+of\s+[\p{L}0-9 .'-]{1,40}"#,
        #"\bopen\s+emoji\s+keyboard\b"#,
    ]

    private static let conversationRequestCueRegex =
        #"\b(send|share|attach|upload|drop|forward|email|dm|message|pass|need|want|looking for|mind sharing|could you|can you|please|here'?s|here is|attaching|sending|sharing)\b"#

    private static func sanitizeNearbyText(_ text: String, genericButton: Bool) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard genericButton else { return trimmed }
        var cleaned = trimmed
        for pattern in siblingToolbarPatterns {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
        }
        return cleaned
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func predict(
        context: UploadContext,
        watchDirectoryURL: URL,
        config: KondoConfig = KondoConfig(),
        engine: (any DecisionEngine)? = nil,
        useModel: Bool = false,
        catalog: FileCatalog? = nil,
        limit: Int = 8,
        recentUploadPaths: [String] = []
    ) async -> UploadPrediction {
        let start = CFAbsoluteTimeGetCurrent()
        var context = context
        context.buttonLabel = context.buttonLabel.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        let sanitizedNearby = sanitizeNearbyText(context.nearbyText, genericButton: context.isGenericButtonLabel)
        if context.allowedExtensions.isEmpty {
            context.allowedExtensions = UploadContext.requiredExtensions(in: context.buttonLabel + "\n" + sanitizedNearby)
        }

        func retrieve(
            tags: [String] = [],
            types: [DocumentType] = [],
            intent: DocumentIntent? = nil
        ) async -> [MatchedFile] {
            let files = await catalog?.snapshot() ?? FileCatalog.scan(watchDirectoryURL).files
            let ranked = rank(
                files,
                root: watchDirectoryURL,
                tags: tags,
                types: types,
                context: context,
                sanitizedNearby: sanitizedNearby,
                limit: limit,
                config: config,
                intent: intent,
                recentUploadPaths: recentUploadPaths
            )
            guard useModel, let engine, ranked.count >= 2, !Task.isCancelled else {
                return ranked
            }
            let allowSensitive = types.contains { $0.parentCategoryId == "finance_tax" }
            return await rerankMatches(
                ranked,
                files: files,
                context: context,
                sanitizedNearby: sanitizedNearby,
                allowSensitive: allowSensitive,
                engine: engine
            )
        }

        let tier0 = predictTier0(context: context, sanitizedNearby: sanitizedNearby, config: config)

        // 0. A specific field button wins over unrelated prompts elsewhere on the same form.
        let requested = DocumentType.infer(fileName: context.buttonLabel)
        if requested.count == 1, let type = requested.first,
           tier0?.origin != .button || tier0?.categoryIds.contains(type.parentCategoryId) == true {
            let tag = config.category(for: type.parentCategoryId).displayName
            let categoryTags = (type == .resume || type == .receipt) ? [tag] : []
            let matches = await retrieve(tags: categoryTags, types: [type])
            if !matches.isEmpty || (type != .resume && type != .receipt) {
                return UploadPrediction(categoryIds: [type.parentCategoryId], tags: [tag],
                    displayLabel: type.displayName, documentTypes: [type], spotlightKeywords: [type.spotlightKeyword],
                    confidence: 0.95, source: "rule", matchedFiles: matches, evidenceOrigin: .button)
            }
        }

        // Let payment requests refine to paid receipts. Other explicit buttons can skip interpretation.
        if engine == nil || !useModel || tier0?.categoryIds != ["receipts"] {
            if let tier0, tier0.origin == .button, !tier0.categoryIds.isEmpty {
                let tags = tier0.categoryIds.map { config.category(for: $0).displayName }
                let matched = await retrieve(tags: tags)
                return UploadPrediction(
                    categoryIds: tier0.categoryIds,
                    tags: tags,
                    confidence: tier0.confidence,
                    source: "rule",
                    matchedFiles: matched,
                    latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                    evidenceOrigin: .button
                )
            }
        }

        // 1. Fine-grained acceptable document requirements or bundles from button/nearby text only.
        // Never override an explicit button Tier-0 category or parse windowTitle/pageURL noise.
        if tier0?.origin != .button && (!context.isAmbiguousSurface || !context.isGenericButtonLabel) {
            let combinedContextText = [
                context.buttonLabel,
                sanitizedNearby,
            ]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

            if let requirement = DocumentRequirementParser.parse(from: context.buttonLabel) ?? DocumentRequirementParser.parse(from: combinedContextText) {
                let parentIds = Array(NSOrderedSet(array: requirement.documentTypes.map(\.parentCategoryId))) as? [String] ?? []
                let parentTags = parentIds.map { config.category(for: $0).displayName }
                let nonSensitiveTags = parentIds
                    .filter { $0 != "finance_tax" && $0 != "dev_config" }
                    .map { config.category(for: $0).displayName }
                let keywords = requirement.documentTypes.map(\.spotlightKeyword)
                let matched = await retrieve(tags: nonSensitiveTags, types: requirement.documentTypes)
                return UploadPrediction(
                    categoryIds: parentIds,
                    tags: parentTags,
                    displayLabel: requirement.displayLabel,
                    documentTypes: requirement.documentTypes,
                    spotlightKeywords: keywords,
                    confidence: requirement.confidence,
                    source: "requirement",
                    matchedFiles: matched,
                    latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                    evidenceOrigin: .requirement
                )
            }
        }

        let isAmbiguousUpload = context.isAmbiguousSurface
            || (context.isGenericButtonLabel && !context.recentConversationTail.isEmpty)
        let hasUsableContext = !context.isGenericButtonLabel
            || !sanitizedNearby.isEmpty
            || !context.recentConversationTail.isEmpty

        if useModel, hasUsableContext, let engine {
            let outcome = await DocumentIntent.interpretUpload(
                context: context,
                sanitizedNearbyText: sanitizedNearby,
                config: config,
                engine: engine
            )
            switch outcome {
            case .matched(let intent):
                if let category = intent.category {
                    let isSensitive = ["finance_tax", "dev_config"].contains(category)
                    let sensitiveAllowed = !isSensitive
                        || (tier0?.origin == .button && tier0?.categoryIds.contains(category) == true)
                        || (!isAmbiguousUpload && tier0?.categoryIds.contains(category) == true)
                    let notVetoedByButton = tier0 == nil
                        || tier0?.origin != .button
                        || tier0?.categoryIds.contains(category) == true
                        || tier0?.categoryIds == ["documents"]
                    if sensitiveAllowed && notVetoedByButton {
                        let tags = [config.category(for: category).displayName]
                        let types = intent.type.map { [$0] } ?? []
                        let matches = await retrieve(tags: tags, types: types, intent: intent)
                        if !matches.isEmpty || intent.wantsPayment || !types.isEmpty {
                            return UploadPrediction(
                                categoryIds: [category],
                                tags: tags,
                                displayLabel: intent.wantsPayment ? "Proof of payment" : intent.type?.displayName ?? tags[0],
                                documentTypes: types,
                                confidence: intent.confidence,
                                source: "d1-2B",
                                matchedFiles: matches,
                                latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                                evidenceOrigin: .model
                            )
                        }
                    }
                }
            case .abstained:
                // The model read the surface and found no concrete artifact named. That
                // verdict outranks incidental URL, window-title, nearby, and extension
                // matches: Kondo stays out of the way instead of filtering anyway. An
                // explicit clicked-button category survives (step 0.5 already returned it
                // in the no-engine case; with the engine it still falls through below).
                if tier0?.origin != .button {
                    return UploadPrediction(
                        categoryIds: [],
                        tags: [],
                        confidence: 0.0,
                        source: "none",
                        matchedFiles: [],
                        latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                    )
                }
            case .unavailable:
                break
            }
        }

        if let tier0, !tier0.categoryIds.isEmpty {
            let tags = tier0.categoryIds.map { config.category(for: $0).displayName }
            let matched = await retrieve(tags: tags)
            return UploadPrediction(
                categoryIds: tier0.categoryIds,
                tags: tags,
                confidence: tier0.confidence,
                source: "rule",
                matchedFiles: matched,
                latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                evidenceOrigin: Self.evidenceOrigin(for: tier0.origin)
            )
        }

        return UploadPrediction(
            categoryIds: [],
            tags: [],
            confidence: 0.0,
            source: "none",
            matchedFiles: [],
            latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        )
    }

    public static func findMatchingFiles(
        in watchDirectoryURL: URL,
        forTags predictedTags: [String],
        allowedExtensions: [String] = [],
        limit: Int = 8
    ) -> [MatchedFile] {
        rank(FileCatalog.scan(watchDirectoryURL).files, root: watchDirectoryURL,
             tags: predictedTags, types: [], context: UploadContext(allowedExtensions: allowedExtensions), limit: limit)
    }

    public static func findMatchingFilesForDocumentTypes(
        in watchDirectoryURL: URL,
        documentTypes: [DocumentType],
        allowedExtensions: [String] = [],
        limit: Int = 8
    ) -> [MatchedFile] {
        guard !documentTypes.isEmpty else { return [] }
        return rank(FileCatalog.scan(watchDirectoryURL).files, root: watchDirectoryURL,
                    tags: [], types: documentTypes, context: UploadContext(allowedExtensions: allowedExtensions), limit: limit)
    }

    private static func rerankMatches(
        _ matches: [MatchedFile],
        files: [CatalogFile],
        context: UploadContext,
        sanitizedNearby: String,
        allowSensitive: Bool,
        engine: any DecisionEngine
    ) async -> [MatchedFile] {
        let prompt = [
            context.buttonLabel,
            sanitizedNearby,
            context.recentConversationTail,
            context.windowTitle,
            context.urlHintTokens.joined(separator: " "),
        ]
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        .joined(separator: " ")
        guard !prompt.isEmpty else { return matches }

        let byID = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
        let candidates = matches.prefix(CandidateReranker.maxCandidates).compactMap { byID[$0.id] }
        guard candidates.count >= 2 else { return matches }

        let scores = await CandidateReranker.rerank(
            query: prompt,
            candidates: candidates,
            engine: engine,
            allowSensitiveContent: allowSensitive
        )
        guard !scores.isEmpty else { return matches }

        return matches.map { item in
            let boost = (scores[item.id] ?? 0.0) * 1.5
            return MatchedFile(
                path: item.path,
                name: item.name,
                tags: item.tags,
                modifiedTimestamp: item.modifiedTimestamp,
                matchScore: item.matchScore + boost
            )
        }.sorted {
            if $0.matchScore != $1.matchScore { return $0.matchScore > $1.matchScore }
            if $0.modifiedTimestamp != $1.modifiedTimestamp { return $0.modifiedTimestamp > $1.modifiedTimestamp }
            return $0.path < $1.path
        }
    }

    private static func rank(_ files: [CatalogFile], root: URL, tags: [String],
                             types: [DocumentType], context: UploadContext,
                             sanitizedNearby: String? = nil, limit: Int,
                             config: KondoConfig = KondoConfig(), intent: DocumentIntent? = nil,
                             recentUploadPaths: [String] = []) -> [MatchedFile] {
        let rootDepth = root.pathComponents.count
        let wanted = Set(tags.map { $0.lowercased() })
        let keywords = Set(types.map { $0.spotlightKeyword })
        let extensions = Set(context.allowedExtensions.map {
            $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". \n\t"))
        }.filter { !$0.isEmpty })
        func terms(_ text: String) -> Set<String> {
            Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }
                .filter { $0.count > 2 }.map(String.init))
        }
        let effectiveNearby = sanitizedNearby ?? sanitizeNearbyText(context.nearbyText, genericButton: context.isGenericButtonLabel)
        let urlTokenSet = Set(context.urlHintTokens)
        let hints = terms([
            context.buttonLabel,
            effectiveNearby,
            context.recentConversationTail,
            context.windowTitle,
            context.urlHintTokens.joined(separator: " "),
        ].joined(separator: " "))
            .subtracting([
                "file", "files", "upload", "choose", "attach", "pdf", "jpg", "jpeg", "png",
                "the", "your", "and", "for", "from", "here", "with", "this", "that",
                "resume", "resumes", "receipt", "receipts", "invoice", "invoices",
                "photo", "photos", "image", "images", "screenshot", "screenshots",
                "document", "documents", "video", "audio", "cover", "letter", "portfolio",
                "application", "apply", "autofill", "field", "fields", "key",
            ])
        let queryTokens = DocumentProfile.tokens(hints.joined(separator: " "))
        let now = Date().timeIntervalSince1970
        let recentUploads = Set(recentUploadPaths)
        let allowsCategoryTagFallback = !types.isEmpty
            && types.allSatisfy { !["finance_tax", "dev_config"].contains($0.parentCategoryId) }
        var matches: [MatchedFile] = []
        for file in files {
            if Task.isCancelled { return [] }
            guard extensions.isEmpty || extensions.contains(file.url.pathExtension.lowercased()) else { continue }
            var labels = file.tags
            let parent = file.url.deletingLastPathComponent()
            if parent.pathComponents.count > rootDepth, !labels.contains(parent.lastPathComponent) {
                labels.append(parent.lastPathComponent)
            }
            let profile = file.profile
            if intent != nil, profile?.sensitive == true, types.isEmpty, intent?.wantsPayment != true { continue }
            if let profile, profile.category != "other" {
                labels.append(config.category(for: profile.category).displayName)
            }
            if intent?.wantsPayment == true && (profile?.paymentProbability ?? 0) < 0.7 { continue }
            let overlap = wanted.intersection(labels.map { $0.lowercased() }).count
            let explicit = !keywords.isDisjoint(with: file.keywords.map { $0.lowercased() })
            let inferred = types.contains { type in
                file.name.replacingOccurrences(of: "_", with: " ")
                    .range(of: type.matchRegex, options: [.regularExpression, .caseInsensitive]) != nil
            }
            let typeMatch = profile?.type.map(types.contains) == true
            if types.isEmpty {
                if overlap == 0, !wanted.isEmpty {
                    // A file that just arrived and hasn't been tagged yet can still belong when
                    // its filename names the wanted category: a resume downloaded moments ago
                    // must never be invisible to a resume filter while stale tagged copies show.
                    let inferredCategoryIds = Set(DocumentType.infer(fileName: file.name).map(\.parentCategoryId))
                    let nameMatchesWanted = inferredCategoryIds.contains { id in
                        wanted.contains(config.category(for: id).displayName.lowercased())
                    }
                    guard nameMatchesWanted else { continue }
                }
            } else if !typeMatch && !explicit && !inferred {
                let conflictingProfileType = profile?.type.map { !types.contains($0) } == true
                let inferredAll = DocumentType.infer(fileName: file.name)
                let conflictingNameType = inferredAll.contains { !types.contains($0) }
                guard allowsCategoryTagFallback && overlap > 0 && !conflictingProfileType && !conflictingNameType else {
                    continue
                }
            }
            let fileTerms = terms(file.url.deletingPathExtension().lastPathComponent)
            let relevance = hints.intersection(fileTerms).count
            let urlRelevance = min(4, urlTokenSet.intersection(fileTerms).count) * 3
            let content = profile?.overlap(queryTokens) ?? 0
            let semantic = profile.flatMap { intent?.score($0) } ?? 0
            let evidence = min(4, content) + min(3, relevance) + urlRelevance + semantic
            // Recency breaks ties toward the file the user probably just downloaded. It is
            // deliberately too small to manufacture the >= 2.0 gap that `focusedMatches`
            // requires, so evidence still decides who leads.
            let ageSeconds = now - file.modified.timeIntervalSince1970
            let recencyBoost: Double = ageSeconds <= 900 ? 1.5 : (ageSeconds <= 7200 ? 0.75 : 0)
            // A file confirmed in a previous panel on this domain is what the user came back for.
            let uploadBoost: Double = recentUploads.contains(file.id) ? 3 : 0
            let score = Double(overlap * 4 + evidence) + (typeMatch ? 2 : 0) + (explicit ? 0.5 : 0)
                + recencyBoost + uploadBoost
            matches.append(MatchedFile(path: file.id, name: file.name, tags: file.tags,
                                       modifiedTimestamp: file.modified.timeIntervalSince1970, matchScore: score))
        }
        matches.sort {
            if $0.matchScore != $1.matchScore { return $0.matchScore > $1.matchScore }
            if $0.modifiedTimestamp != $1.modifiedTimestamp { return $0.modifiedTimestamp > $1.modifiedTimestamp }
            return $0.path < $1.path
        }
        return Array(matches.lazy.filter { FileManager.default.fileExists(atPath: $0.path) }.prefix(max(0, limit)))
    }

    // MARK: - Tier 0 Rules

    private static func resolveSingleOrConflict(_ matches: [String]) -> [String]? {
        guard !matches.isEmpty else { return nil }
        let specific = matches.filter { $0 != "documents" }
        if specific.count == 1 {
            return [specific[0]]
        }
        if specific.count >= 2 {
            return nil
        }
        return ["documents"]
    }

    private static func matchConversationRequest(in text: String, validIds: Set<String>) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let tail = trimmed.count > 600 ? String(trimmed.suffix(600)) : trimmed
        let sentences = tail
            .components(separatedBy: CharacterSet(charactersIn: "\n.!?"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !sentences.isEmpty else { return [] }

        let sensitiveIds: Set<String> = ["finance_tax", "dev_config"]
        for sentence in sentences.suffix(4).reversed() {
            guard sentence.range(of: conversationRequestCueRegex, options: [.regularExpression, .caseInsensitive]) != nil else {
                continue
            }
            let rawMatches = matchPatterns(in: sentence, validIds: validIds)
            guard !rawMatches.isEmpty else { continue }
            if !sensitiveIds.isDisjoint(with: rawMatches) {
                return []
            }
            guard let resolved = resolveSingleOrConflict(rawMatches) else {
                return []
            }
            return resolved
        }
        return []
    }

    fileprivate static func hasMatchingRequest(_ context: UploadContext, categories: [String]) -> Bool {
        !categories.isEmpty && matchConversationRequest(in: context.recentConversationTail,
            validIds: Set(KondoConfig().categories.map(\.id))) == categories
    }

    private static func predictTier0(
        context: UploadContext,
        sanitizedNearby: String,
        config: KondoConfig
    ) -> Tier0Result? {
        let validIds = Set(config.categories.map(\.id).filter { $0 != "other" })

        // 1. Explicit clicked button label (highest trust)
        if !context.isGenericButtonLabel {
            let buttonMatches = matchPatterns(in: context.buttonLabel, validIds: validIds)
            if let resolved = resolveSingleOrConflict(buttonMatches) {
                return Tier0Result(categoryIds: resolved, confidence: 0.94, origin: .button)
            }
        }

        // 2. Non-ambiguous nearby form instructions
        if !context.isAmbiguousSurface {
            let nearbyMatches = matchPatterns(in: sanitizedNearby, validIds: validIds)
            if let resolved = resolveSingleOrConflict(nearbyMatches) {
                return Tier0Result(categoryIds: resolved, confidence: 0.90, origin: .nearby)
            }

            // 3. Dedicated page URL (checked before window title so generic words like "Form" don't override ATS domains)
            let urlMatches = matchPatterns(in: context.pageURL, validIds: validIds)
            if let resolved = resolveSingleOrConflict(urlMatches) {
                return Tier0Result(categoryIds: resolved, confidence: 0.88, origin: .url)
            }
        }

        // 4. Conversational / ambiguous surface request-framed matching
        if context.isAmbiguousSurface || !context.recentConversationTail.isEmpty {
            let convMatches = matchConversationRequest(in: context.recentConversationTail, validIds: validIds)
            if !convMatches.isEmpty {
                return Tier0Result(categoryIds: convMatches, confidence: 0.86, origin: .conversation)
            }
            if context.isAmbiguousSurface {
                let nearbyConvMatches = matchConversationRequest(in: sanitizedNearby, validIds: validIds)
                if !nearbyConvMatches.isEmpty {
                    return Tier0Result(categoryIds: nearbyConvMatches, confidence: 0.86, origin: .conversation)
                }
            }
        }

        // 5. Window title + app name (never used on ambiguous/chat surfaces)
        if !context.isAmbiguousSurface {
            let secondaryText = [context.windowTitle, context.appName]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let secondaryMatches = matchPatterns(in: secondaryText, validIds: validIds)
            if let resolved = resolveSingleOrConflict(secondaryMatches) {
                return Tier0Result(categoryIds: resolved, confidence: 0.84, origin: .window)
            }
        }

        // 6. Allowed file extensions
        let extSet = Set(context.allowedExtensions.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }.filter { !$0.isEmpty })

        if !extSet.isEmpty {
            if extSet.isSubset(of: ["csv", "tsv", "json", "jsonl", "xlsx"]), validIds.contains("data_datasets") {
                return Tier0Result(categoryIds: ["data_datasets"], confidence: 0.80, origin: .extensions)
            }
            if extSet.isSubset(of: ["jpg", "jpeg", "png", "heic", "webp"]), validIds.contains("photos") {
                return Tier0Result(categoryIds: ["photos"], confidence: 0.76, origin: .extensions)
            }
            if extSet.isSubset(of: ["mp4", "mov", "mp3", "m4a", "wav", "vtt", "srt"]), validIds.contains("media_recordings") {
                return Tier0Result(categoryIds: ["media_recordings"], confidence: 0.80, origin: .extensions)
            }
        }

        return nil
    }

    private static func matchPatterns(in text: String, validIds: Set<String>) -> [String] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        var matched: [String] = []
        for rule in tier0Patterns where validIds.contains(rule.categoryId) {
            if text.range(of: rule.regex, options: [.regularExpression, .caseInsensitive]) != nil {
                if !matched.contains(rule.categoryId) {
                    matched.append(rule.categoryId)
                }
            }
        }
        return matched
    }
}
