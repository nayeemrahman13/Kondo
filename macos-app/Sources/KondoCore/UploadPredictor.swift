import Foundation

public struct UploadContext: Codable, Equatable, Sendable {
    public var buttonLabel: String
    public var windowTitle: String
    public var appName: String
    public var nearbyText: String
    public var pageURL: String
    public var allowedExtensions: [String]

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
        allowedExtensions: [String] = []
    ) {
        self.buttonLabel = buttonLabel
        self.windowTitle = windowTitle
        self.appName = appName
        self.nearbyText = nearbyText
        self.pageURL = pageURL
        self.allowedExtensions = allowedExtensions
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

    public init(
        categoryIds: [String],
        tags: [String],
        displayLabel: String? = nil,
        documentTypes: [DocumentType] = [],
        spotlightKeywords: [String] = [],
        confidence: Double,
        source: String,
        matchedFiles: [MatchedFile],
        latencyMs: Double = 0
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

    public static func predict(
        context: UploadContext,
        watchDirectoryURL: URL,
        config: KondoConfig = KondoConfig(),
        engine: (any DecisionEngine)? = nil,
        useModel: Bool = false,
        catalog: FileCatalog? = nil,
        limit: Int = 8
    ) async -> UploadPrediction {
        let start = CFAbsoluteTimeGetCurrent()
        var context = context
        if context.allowedExtensions.isEmpty {
            context.allowedExtensions = UploadContext.requiredExtensions(in: context.buttonLabel + "\n" + context.nearbyText)
        }

        func retrieve(tags: [String] = [], types: [DocumentType] = [], intent: DocumentIntent? = nil) async -> [MatchedFile] {
            let files = await catalog?.snapshot() ?? FileCatalog.scan(watchDirectoryURL).files
            return rank(files, root: watchDirectoryURL, tags: tags, types: types, context: context, limit: limit, config: config, intent: intent)
        }

        // 0. Check for fine-grained acceptable document requirements or bundles (e.g. "Proof of Identity: Passport, Driver's License")
        let combinedContextText = [
            context.buttonLabel,
            context.nearbyText,
            context.windowTitle,
            context.pageURL,
        ]
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")

        // A specific field wins over unrelated prompts elsewhere on the same form.
        let requested = DocumentType.infer(fileName: context.buttonLabel)
        if requested.count == 1, let type = requested.first {
            let tag = config.category(for: type.parentCategoryId).displayName
            let matches = await retrieve(types: [type])
            if !matches.isEmpty || (type != .resume && type != .receipt) {
                return UploadPrediction(categoryIds: [type.parentCategoryId], tags: [tag],
                    displayLabel: type.displayName, documentTypes: [type], spotlightKeywords: [type.spotlightKeyword],
                    confidence: 0.95, source: "rule", matchedFiles: matches)
            }
        }

        if let requirement = DocumentRequirementParser.parse(from: combinedContextText) {
            let parentIds = Array(NSOrderedSet(array: requirement.documentTypes.map(\.parentCategoryId))) as? [String] ?? []
            let parentTags = parentIds.map { config.category(for: $0).displayName }
            let keywords = requirement.documentTypes.map(\.spotlightKeyword)
            let matched = await retrieve(types: requirement.documentTypes)
            return UploadPrediction(
                categoryIds: parentIds,
                tags: parentTags,
                displayLabel: requirement.displayLabel,
                documentTypes: requirement.documentTypes,
                spotlightKeywords: keywords,
                confidence: requirement.confidence,
                source: "requirement",
                matchedFiles: matched,
                latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            )
        }

        let (tier0Ids, tier0Confidence) = predictTier0(context: context, config: config)
        // Keep hard requirements above authoritative. Use D1 for less explicit requests.
        let prompt = [context.buttonLabel, context.nearbyText].joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let specific = prompt.lowercased().split { !$0.isLetter }.contains {
            !["upload", "file", "files", "choose", "select", "browse", "attach", "open", "a", "your"].contains($0)
        }
        if useModel, specific, let engine,
           let intent = await DocumentIntent.interpret(prompt, config: config, engine: engine),
           let category = intent.category,
           // Never infer a sensitive upload from ambiguous context alone.
           !["finance_tax", "dev_config"].contains(category) || tier0Ids.contains(category),
           (tier0Ids.isEmpty || tier0Ids.contains(category) || tier0Ids == ["documents"]) {
            let tags = [config.category(for: category).displayName]
            let types = intent.type.map { [$0] } ?? []
            let matches = await retrieve(tags: tags, types: types, intent: intent)
            if !matches.isEmpty || intent.wantsPayment || !types.isEmpty {
                return UploadPrediction(categoryIds: [category], tags: tags,
                    displayLabel: intent.wantsPayment ? "Proof of payment" : intent.type?.displayName ?? tags[0],
                    documentTypes: types, confidence: intent.confidence, source: "d1-2B",
                    matchedFiles: matches, latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000)
            }
        }
        if !tier0Ids.isEmpty {
            let tags = tier0Ids.map { config.category(for: $0).displayName }
            let matched = await retrieve(tags: tags)
            return UploadPrediction(
                categoryIds: tier0Ids,
                tags: tags,
                confidence: tier0Confidence,
                source: "rule",
                matchedFiles: matched,
                latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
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

    private static func rank(_ files: [CatalogFile], root: URL, tags: [String],
                             types: [DocumentType], context: UploadContext, limit: Int,
                             config: KondoConfig = KondoConfig(), intent: DocumentIntent? = nil) -> [MatchedFile] {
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
        let hints = terms([context.buttonLabel, context.nearbyText, context.windowTitle].joined(separator: " "))
            .subtracting(["file", "upload", "choose", "attach", "pdf", "jpg", "png", "the", "your", "and", "for"])
        let queryTokens = DocumentProfile.tokens(hints.joined(separator: " "))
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
                guard wanted.isEmpty || overlap > 0 else { continue }
            } else if !typeMatch && !explicit && !inferred {
                continue
            }
            let relevance = hints.intersection(terms(file.url.deletingPathExtension().lastPathComponent)).count
            let content = profile?.overlap(queryTokens) ?? 0
            let semantic = profile.flatMap { intent?.score($0) } ?? 0
            let evidence = min(4, content) + min(3, relevance) + semantic
            let score = Double(overlap * 4 + evidence) + (typeMatch ? 2 : 0) + (explicit ? 0.5 : 0)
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

    private static func predictTier0(context: UploadContext, config: KondoConfig) -> ([String], Double) {
        let validIds = Set(config.categories.map(\.id).filter { $0 != "other" })

        // 1. Clicked button + nearby text (highest priority)
        let primaryText = [context.buttonLabel, context.nearbyText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let primaryMatches = matchPatterns(in: primaryText, validIds: validIds)
        if !primaryMatches.isEmpty {
            return (Array(primaryMatches.prefix(config.maxTags)), 0.92)
        }

        // 2. Page URL (checked before window title so generic words like "Form" don't override ATS domains)
        let urlMatches = matchPatterns(in: context.pageURL, validIds: validIds)
        if !urlMatches.isEmpty {
            return (Array(urlMatches.prefix(config.maxTags)), 0.88)
        }

        // 3. Window title + app name
        let secondaryText = [context.windowTitle, context.appName]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let secondaryMatches = matchPatterns(in: secondaryText, validIds: validIds)
        if !secondaryMatches.isEmpty {
            return (Array(secondaryMatches.prefix(config.maxTags)), 0.84)
        }

        // 4. Allowed file extensions
        let extSet = Set(context.allowedExtensions.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }.filter { !$0.isEmpty })

        if !extSet.isEmpty {
            if extSet.isSubset(of: ["csv", "tsv", "json", "jsonl", "xlsx"]), validIds.contains("data_datasets") {
                return (["data_datasets"], 0.80)
            }
            if extSet.isSubset(of: ["jpg", "jpeg", "png", "heic", "webp"]), validIds.contains("photos") {
                return (["photos"], 0.76)
            }
            if extSet.isSubset(of: ["mp4", "mov", "mp3", "m4a", "wav", "vtt", "srt"]), validIds.contains("media_recordings") {
                return (["media_recordings"], 0.80)
            }
        }

        return ([], 0.0)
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
