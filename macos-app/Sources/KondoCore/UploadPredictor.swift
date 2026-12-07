import Foundation

public struct UploadContext: Codable, Equatable, Sendable {
    public var buttonLabel: String
    public var windowTitle: String
    public var appName: String
    public var nearbyText: String
    public var pageURL: String
    public var allowedExtensions: [String]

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
        limit: Int = 8
    ) async -> UploadPrediction {
        let start = CFAbsoluteTimeGetCurrent()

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

        if let requirement = DocumentRequirementParser.parse(from: combinedContextText) {
            let parentIds = Array(NSOrderedSet(array: requirement.documentTypes.map(\.parentCategoryId))) as? [String] ?? []
            let parentTags = parentIds.map { config.category(for: $0).displayName }
            let keywords = requirement.documentTypes.map(\.spotlightKeyword)
            let matched = findMatchingFilesForDocumentTypes(
                in: watchDirectoryURL,
                documentTypes: requirement.documentTypes,
                allowedExtensions: context.allowedExtensions,
                limit: limit
            )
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
        if !tier0Ids.isEmpty && (tier0Confidence >= 0.75 || !useModel || engine == nil) {
            let tags = tier0Ids.map { config.category(for: $0).displayName }
            let matched = findMatchingFiles(
                in: watchDirectoryURL,
                forTags: tags,
                allowedExtensions: context.allowedExtensions,
                limit: limit
            )
            return UploadPrediction(
                categoryIds: tier0Ids,
                tags: tags,
                confidence: tier0Confidence,
                source: "rule",
                matchedFiles: matched,
                latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            )
        }

        if useModel, let engine {
            let stateLines = [
                "Upload Dialog Context",
                "Application: \(context.appName.isEmpty ? "(unknown)" : context.appName)",
                "Window Title: \(context.windowTitle.isEmpty ? "(unknown)" : context.windowTitle)",
                "Page URL: \(context.pageURL.isEmpty ? "(unknown)" : context.pageURL)",
                "Clicked Button: \(context.buttonLabel.isEmpty ? "(unknown)" : context.buttonLabel)",
                "Nearby Text: \(context.nearbyText.isEmpty ? "(none)" : context.nearbyText)",
                "Allowed Extensions: \(context.allowedExtensions.isEmpty ? "(any)" : context.allowedExtensions.joined(separator: ", "))",
            ]
            let questions: [String: SystemOneQuestion] = [
                "category": .choice(
                    instructions: "Which download category is the user most likely trying to upload?",
                    criteria: config.categoryCriteria
                ),
            ]
            if let resp = try? await engine.decide(state: stateLines.joined(separator: "\n"), questions: questions, images: []),
               let ans = resp.answers["category"] {
                var selectedIds: [String] = []
                if let primary = ans.choice, primary != "other", (ans.confidence ?? 0) >= 0.45 {
                    selectedIds.append(primary)
                }
                for (cid, prob) in (ans.probabilities ?? [:]).sorted(by: { $0.value > $1.value }) {
                    if cid != "other", prob >= config.tagThreshold, !selectedIds.contains(cid) {
                        selectedIds.append(cid)
                    }
                    if selectedIds.count >= config.maxTags {
                        break
                    }
                }
                let tags = selectedIds.map { config.category(for: $0).displayName }
                let matched = findMatchingFiles(
                    in: watchDirectoryURL,
                    forTags: tags,
                    allowedExtensions: context.allowedExtensions,
                    limit: limit
                )
                return UploadPrediction(
                    categoryIds: selectedIds,
                    tags: tags,
                    confidence: ans.confidence ?? 0.0,
                    source: "d1-2B",
                    matchedFiles: matched,
                    latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                )
            }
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
        let fm = FileManager.default
        let resolvedDir = watchDirectoryURL.standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedDir.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let wantedLower = Set(predictedTags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let extFilter = Set(allowedExtensions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }.filter { !$0.isEmpty })

        var candidates: [URL: [String]] = [:]

        func addCandidate(_ url: URL, extraTags: [String] = []) {
            let name = url.lastPathComponent
            guard !name.isEmpty, !name.hasPrefix(".") else { return }
            let ext = url.pathExtension.lowercased()
            guard !FileExtensionSets.temporary.contains(ext) else { return }
            if !extFilter.isEmpty && !extFilter.contains(ext) { return }

            let std = url.standardizedFileURL
            var tags = candidates[std] ?? []
            for t in FinderTags.readTagNames(at: std) where !tags.contains(t) {
                tags.append(t)
            }
            for t in extraTags where !t.isEmpty && !tags.contains(t) {
                tags.append(t)
            }
            candidates[std] = tags
        }

        if let topEntries = try? fm.contentsOfDirectory(
            at: resolvedDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in topEntries {
                let vals = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                if vals?.isRegularFile == true {
                    addCandidate(entry)
                } else if vals?.isDirectory == true {
                    let dirName = entry.lastPathComponent
                    if wantedLower.isEmpty || wantedLower.contains(dirName.lowercased()) {
                        if let subEntries = try? fm.contentsOfDirectory(
                            at: entry,
                            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                            options: [.skipsHiddenFiles]
                        ) {
                            for sub in subEntries {
                                if (try? sub.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                                    addCandidate(sub, extraTags: [dirName])
                                }
                            }
                        }
                    }
                }
            }
        }

        var ranked: [MatchedFile] = []
        for (url, tags) in candidates {
            let attrs = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let tagsLower = Set(tags.map { $0.lowercased() })
            let overlap = wantedLower.intersection(tagsLower).count
            if !wantedLower.isEmpty && overlap == 0 {
                continue
            }
            let score = Double(overlap) + (mtime / 1e12)
            ranked.append(
                MatchedFile(
                    path: url.path,
                    name: url.lastPathComponent,
                    tags: tags,
                    modifiedTimestamp: mtime,
                    matchScore: score
                )
            )
        }

        ranked.sort { lhs, rhs in
            if lhs.matchScore != rhs.matchScore {
                return lhs.matchScore > rhs.matchScore
            }
            return lhs.modifiedTimestamp > rhs.modifiedTimestamp
        }
        return Array(ranked.prefix(limit))
    }

    /// Finds and ranks local files matching any of the requested fine-grained document types
    /// (via invisible `kMDItemKeywords` or filename inference).
    public static func findMatchingFilesForDocumentTypes(
        in watchDirectoryURL: URL,
        documentTypes: [DocumentType],
        allowedExtensions: [String] = [],
        limit: Int = 8
    ) -> [MatchedFile] {
        guard !documentTypes.isEmpty else { return [] }
        let fm = FileManager.default
        let resolvedDir = watchDirectoryURL.standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedDir.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let wantedTypes = Set(documentTypes)
        let wantedKeywords = Set(documentTypes.map { $0.spotlightKeyword.lowercased() })
        let extFilter = Set(allowedExtensions.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }.filter { !$0.isEmpty })

        var filesToInspect: [URL] = []
        if let topEntries = try? fm.contentsOfDirectory(
            at: resolvedDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in topEntries {
                let vals = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                if vals?.isRegularFile == true {
                    filesToInspect.append(entry)
                } else if vals?.isDirectory == true {
                    if let subEntries = try? fm.contentsOfDirectory(
                        at: entry,
                        includingPropertiesForKeys: [.isRegularFileKey],
                        options: [.skipsHiddenFiles]
                    ) {
                        for sub in subEntries {
                            if (try? sub.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                                filesToInspect.append(sub)
                            }
                        }
                    }
                }
            }
        }

        var ranked: [MatchedFile] = []
        for url in filesToInspect {
            let name = url.lastPathComponent
            guard !name.isEmpty, !name.hasPrefix(".") else { continue }
            let ext = url.pathExtension.lowercased()
            guard !FileExtensionSets.temporary.contains(ext) else { continue }
            if !extFilter.isEmpty && !extFilter.contains(ext) { continue }

            let std = url.standardizedFileURL
            let fileKeywords = Set(SpotlightKeywords.readKeywords(at: std).map { $0.lowercased() })
            let keywordOverlap = wantedKeywords.intersection(fileKeywords).count

            let inferredTypes = Set(DocumentType.infer(fileName: name))
            let nameOverlap = wantedTypes.intersection(inferredTypes).count

            let totalOverlap = max(keywordOverlap, nameOverlap)
            guard totalOverlap > 0 else { continue }

            let attrs = (try? fm.attributesOfItem(atPath: std.path)) ?? [:]
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            // Prefer explicitly Spotlight-keyword-indexed matches slightly over filename-only matches
            let keywordBonus = keywordOverlap > 0 ? 0.5 : 0.0
            let score = Double(totalOverlap) + keywordBonus + (mtime / 1e12)

            ranked.append(
                MatchedFile(
                    path: std.path,
                    name: name,
                    tags: FinderTags.readTagNames(at: std),
                    modifiedTimestamp: mtime,
                    matchScore: score
                )
            )
        }

        ranked.sort { lhs, rhs in
            if lhs.matchScore != rhs.matchScore {
                return lhs.matchScore > rhs.matchScore
            }
            return lhs.modifiedTimestamp > rhs.modifiedTimestamp
        }
        return Array(ranked.prefix(limit))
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
