import Foundation

public struct OrganizationPlan: Codable, Equatable, Sendable {
    public let sourcePath: String
    public let destinationPath: String
    public let mode: OrganizationMode
    public let categoryId: String
    public let categoryDisplayName: String
    public let tags: [String]
    public let documentTypes: [DocumentType]
    public let actions: [ActionObligation]
    public let isSensitive: Bool
    public let confidence: Double
    public let source: String
    public let renamed: Bool

    public init(
        sourcePath: String,
        destinationPath: String,
        mode: OrganizationMode,
        categoryId: String,
        categoryDisplayName: String,
        tags: [String],
        documentTypes: [DocumentType] = [],
        actions: [ActionObligation] = [],
        isSensitive: Bool,
        confidence: Double,
        source: String,
        renamed: Bool
    ) {
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.mode = mode
        self.categoryId = categoryId
        self.categoryDisplayName = categoryDisplayName
        self.tags = tags
        self.documentTypes = documentTypes
        self.actions = actions
        self.isSensitive = isSensitive
        self.confidence = confidence
        self.source = source
        self.renamed = renamed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourcePath = try container.decode(String.self, forKey: .sourcePath)
        destinationPath = try container.decode(String.self, forKey: .destinationPath)
        mode = try container.decode(OrganizationMode.self, forKey: .mode)
        categoryId = try container.decode(String.self, forKey: .categoryId)
        categoryDisplayName = try container.decode(String.self, forKey: .categoryDisplayName)
        tags = try container.decode([String].self, forKey: .tags)
        documentTypes = try container.decodeIfPresent([DocumentType].self, forKey: .documentTypes) ?? []
        actions = try container.decodeIfPresent([ActionObligation].self, forKey: .actions) ?? []
        isSensitive = try container.decode(Bool.self, forKey: .isSensitive)
        confidence = try container.decode(Double.self, forKey: .confidence)
        source = try container.decode(String.self, forKey: .source)
        renamed = try container.decode(Bool.self, forKey: .renamed)
    }
}

public struct FileOrganizer: Sendable {
    public let config: KondoConfig

    private let catalog: FileCatalog?

    public init(config: KondoConfig, catalog: FileCatalog? = nil) {
        self.catalog = catalog
        self.config = config
    }

    public func plan(
        for fileURL: URL,
        in watchDirectoryURL: URL,
        engine: any DecisionEngine
    ) async throws -> OrganizationPlan {
        let standardizedFile = fileURL.standardizedFileURL
        let standardizedWatch = watchDirectoryURL.standardizedFileURL
        let ext = standardizedFile.pathExtension.lowercased()

        // Tier 0: deterministic installer rule
        if FileExtensionSets.installers.contains(ext) {
            let cat = config.category(for: "installers")
            let dest = computeDestination(
                sourceURL: standardizedFile,
                watchDir: standardizedWatch,
                category: cat,
                proposedBaseName: nil
            )
            return OrganizationPlan(
                sourcePath: standardizedFile.path,
                destinationPath: dest.path,
                mode: config.mode,
                categoryId: cat.id,
                categoryDisplayName: cat.displayName,
                tags: [cat.displayName],
                isSensitive: false,
                confidence: 0.99,
                source: "rule",
                renamed: dest.lastPathComponent != standardizedFile.lastPathComponent
            )
        }

        let revision = DocumentRevision(standardizedFile)
        let evidence = FileExtractor.extract(
            from: standardizedFile,
            maxTextChars: config.maxTextChars,
            maxImageEdge: config.maxImageEdge
        )

        let response: SystemOneResponse
        if let catalog, let revision {
            response = try await catalog.classify(url: standardizedFile, revision: revision, evidence: evidence,
                                                  config: config, engine: engine)
        } else {
            response = try await Self.classify(evidence, config: config, engine: engine)
        }

        let categoryAnswer = response.answers["category"]
        let rawChoice = categoryAnswer?.choice ?? "other"
        let primaryConfidence = categoryAnswer?.confidence ?? 0.0
        let probabilities = categoryAnswer?.probabilities ?? [:]

        let primaryId: String
        if primaryConfidence >= config.confidenceThreshold {
            primaryId = rawChoice
        } else {
            primaryId = "other"
        }
        let primaryCategory = config.category(for: primaryId)

        let sensitiveAnswer = response.answers["is_sensitive"]
        let sensitiveConf = sensitiveAnswer?.effectiveConfidence ?? 0.0
        let isSensitive = (sensitiveAnswer?.isAffirmative == true) && (sensitiveConf >= config.sensitiveThreshold)

        // Multi-label tag selection from calibrated probabilities
        var selectedCategoryIds: [String] = []
        if primaryId != "other" {
            selectedCategoryIds.append(primaryId)
        }
        let sortedProbs = probabilities.sorted { $0.value > $1.value }
        for (cid, prob) in sortedProbs {
            if selectedCategoryIds.count >= config.maxTags {
                break
            }
            if cid == "other" || selectedCategoryIds.contains(cid) {
                continue
            }
            if prob >= config.tagThreshold {
                selectedCategoryIds.append(cid)
            }
        }
        if selectedCategoryIds.isEmpty {
            selectedCategoryIds = [primaryCategory.id]
        }

        var tags = selectedCategoryIds.map { config.category(for: $0).displayName }
        if config.tagSensitive && isSensitive && !tags.contains("Sensitive") {
            tags.append("Sensitive")
        }

        // Optional Pass 2 renaming (only when explicitly enabled for the category and filename is generic)
        var proposedBaseName: String?
        let screenshot = evidence.isScreenshot || primaryCategory.id == "screenshots"
        let renameCategory = screenshot ? config.category(for: "screenshots") : primaryCategory
        if shouldAttemptRename(for: standardizedFile, category: renameCategory) {
            if screenshot {
                if renameCategory.id == "screenshots", evidence.mimeType.hasPrefix("image/"),
                   let sensitiveAnswer, !sensitiveAnswer.isAffirmative,
                   sensitiveAnswer.value != nil || sensitiveAnswer.noul != nil {
                    proposedBaseName = try await ScreenshotNaming.propose(
                        evidence, engine: engine, threshold: config.confidenceThreshold
                    )
                }
            } else {
                proposedBaseName = try await proposeDescriptiveBaseName(
                    evidence: evidence, category: primaryCategory, engine: engine
                )
            }
        }

        let dest = computeDestination(
            sourceURL: standardizedFile,
            watchDir: standardizedWatch,
            category: primaryCategory,
            proposedBaseName: proposedBaseName
        )

        let inferredDocTypes = DocumentType.infer(
            fileName: evidence.fileName,
            textPreview: evidence.textPreview
        )
        let modelDocAnswer = response.answers["document_type"]
        let effectiveDocType: DocumentType? = if (modelDocAnswer?.confidence ?? 0) >= 0.75,
            let predicted = modelDocAnswer?.choice.flatMap(DocumentType.init(rawValue:)) {
            predicted
        } else {
            inferredDocTypes.first
        }
        let detectedActions = ActionObligation.detect(
            from: response,
            category: primaryCategory.id,
            documentType: effectiveDocType
        )
        if config.tagActions {
            for action in detectedActions where !tags.contains(action.displayName) {
                tags.append(action.displayName)
            }
        }

        return OrganizationPlan(
            sourcePath: standardizedFile.path,
            destinationPath: dest.path,
            mode: config.mode,
            categoryId: primaryCategory.id,
            categoryDisplayName: primaryCategory.displayName,
            tags: tags,
            documentTypes: inferredDocTypes,
            actions: detectedActions,
            isSensitive: isSensitive,
            confidence: primaryConfidence,
            source: "d1-2B",
            renamed: dest.lastPathComponent != standardizedFile.lastPathComponent
        )
    }

    static func classify(_ evidence: ExtractedEvidence, config: KondoConfig,
                         engine: any DecisionEngine) async throws -> SystemOneResponse {
        let state = evidence.renderStateText()
        let images = evidence.imageDataURL.map { [$0] } ?? []

        // Pass 1: core 4-question classification kept isolated to prevent sibling drift on document_type/paid.
        let coreQuestions: [String: SystemOneQuestion] = [
            "category": .choice(
                instructions: "Choose the single best primary category for this downloaded file.",
                criteria: config.categoryCriteria
            ),
            "is_sensitive": .noul(
                instructions: "Does this file contain sensitive personal, tax, banking, medical, credential, ID, or legal records (such as W-2, 1099, passport, driver's license, SSN, bank account/wire details, API keys, or signed contracts)? Answer no for routine purchase receipts, hotel/travel bills, or ordinary vendor invoices."
            ),
            "document_type": .choice(
                instructions: "Identify the document itself from its content. Ignore types merely mentioned. Choose other if unclear.",
                criteria: DocumentProfile.typeCriteria
            ),
            "paid": .noul(instructions: "Does this confirm a completed purchase payment, excluding refunds and unpaid invoices?"),
        ]
        let coreResponse = try await engine.decide(
            state: state,
            questions: coreQuestions,
            images: images
        )

        let catAnswer = coreResponse.answers["category"]
        if let catChoice = catAnswer?.choice,
           (catAnswer?.confidence ?? 0.0) >= config.confidenceThreshold,
           ActionObligation.nonActionCategories.contains(catChoice) {
            return coreResponse
        }

        // Pass 2: isolated action/obligation pass (graceful fallback on non-cancellation error).
        let actionQuestions: [String: SystemOneQuestion] = [
            "needs_action": .noul(instructions: "Does this document still require action from the recipient, such as paying an unpaid bill or invoice, signing a contract or form, or responding before a deadline? Answer no for completed receipts, reference material, or informational documents."),
            "obligation": .choice(
                instructions: "If this document belongs to an active expense or tax workflow, choose the best workflow label; otherwise choose none.",
                criteria: ActionObligation.workflowCriteria
            ),
        ]
        do {
            try Task.checkCancellation()
            let actionResponse = try await engine.decide(
                state: state,
                questions: actionQuestions,
                images: images
            )
            var merged = coreResponse.answers
            for (key, value) in actionResponse.answers where merged[key] == nil {
                merged[key] = value
            }
            let totalLatency: Double? = switch (coreResponse.latencyMs, actionResponse.latencyMs) {
            case let (a?, b?): a + b
            case let (a?, nil): a
            case let (nil, b?): b
            case (nil, nil): nil
            }
            return SystemOneResponse(answers: merged, latencyMs: totalLatency)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return coreResponse
        }
    }

    @discardableResult
    public func apply(
        plan: OrganizationPlan,
        ledger: Ledger? = nil
    ) async throws -> OperationRecord? {
        let fm = FileManager.default
        let sourceURL = URL(fileURLWithPath: plan.sourcePath)
        var targetURL = URL(fileURLWithPath: plan.destinationPath)

        guard fm.fileExists(atPath: sourceURL.path) else {
            return nil
        }

        let previousRawTags = FinderTags.readRawEntries(at: sourceURL)

        if targetURL.path != sourceURL.path {
            let destDir = targetURL.deletingLastPathComponent()
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            targetURL = uniqueDestinationURL(for: targetURL)
            try fm.moveItem(at: sourceURL, to: targetURL)
        }

        var appliedTags: [String] = []
        if plan.mode == .tags || plan.mode == .both {
            try FinderTags.applyTags(plan.tags, to: targetURL, colors: config.tagColorsMap, merge: true)
            appliedTags = plan.tags
        }
        if !plan.documentTypes.isEmpty {
            let keywords = plan.documentTypes.map(\.spotlightKeyword)
            _ = try? SpotlightKeywords.applyKeywords(keywords, to: targetURL, merge: true)
        }

        let decisionData = (try? JSONEncoder().encode(plan)) ?? Data()
        let decisionJSON = String(data: decisionData, encoding: .utf8) ?? "{}"

        if let ledger {
            try await ledger.recordSeen(url: targetURL)
            return try await ledger.recordOperation(
                sourcePath: sourceURL.path,
                destPath: targetURL.path,
                mode: plan.mode.rawValue,
                categoryId: plan.categoryId,
                appliedTags: appliedTags,
                previousRawTags: previousRawTags,
                confidence: plan.confidence,
                source: plan.source,
                status: "applied",
                decisionJSON: decisionJSON
            )
        }
        return nil
    }

    // MARK: - Helpers

    private func shouldAttemptRename(for fileURL: URL, category: CategorySpec) -> Bool {
        guard category.allowRename else { return false }
        if config.mode == .tags && !config.renameInTagMode {
            return false
        }
        return Self.isGenericFilename(fileURL.deletingPathExtension().lastPathComponent)
    }

    public static func isGenericFilename(_ stem: String) -> Bool {
        let trimmed = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let patterns = [
            #"^(IMG|DSC|PXL|DCIM|PHOTO|IMAGE|VID|MOV|SCAN)[_\-\s]?\d+"#,
            #"^Screen\s?Shot\s+\d{4}"#,
            #"^Screenshot\s+\d{4}"#,
            #"^(download|document|untitled|file|attachment|image|photo)(\s*\(\d+\)|\s*\d+)?$"#,
            #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}"#,
        ]
        for pat in patterns {
            if trimmed.range(of: pat, options: [.regularExpression, .caseInsensitive]) != nil {
                return true
            }
        }
        return false
    }

    private func proposeDescriptiveBaseName(
        evidence: ExtractedEvidence,
        category: CategorySpec,
        engine: any DecisionEngine
    ) async throws -> String? {
        let subjectCriteria: [String: String] = [
            "portrait": "Person, headshot, selfie, or group portrait",
            "pet": "Dog, cat, or other pet",
            "travel_landscape": "Travel scenery, landscape, architecture, or outdoors",
            "food": "Food, meal, restaurant, or coffee",
            "app_ui_screenshot": "Software app, browser, IDE, or terminal screenshot",
            "document_scan": "Scanned form, receipt, ID card, or printed document",
            "other_image": "General photo or visual capture",
        ]
        let questions: [String: SystemOneQuestion] = [
            "subject": .choice(
                instructions: "Pick the short subject label that best describes this image or screenshot.",
                criteria: subjectCriteria
            ),
        ]
        let images = evidence.imageDataURL.map { [$0] } ?? []
        let resp = try await engine.decide(
            state: evidence.renderStateText(),
            questions: questions,
            images: images
        )
        guard let subject = resp.answers["subject"]?.choice, !subject.isEmpty else {
            return nil
        }
        let dateStamp = Self.extractDateStamp(from: evidence)
        let slug = Self.sanitizeBaseName("\(category.displayName)_\(subject)_\(dateStamp)")
        return slug.isEmpty ? nil : slug
    }

    private static func extractDateStamp(from evidence: ExtractedEvidence) -> String {
        if let raw = evidence.exifSummary["date_taken"], raw.count >= 10 {
            let prefix = String(raw.prefix(10)).replacingOccurrences(of: ":", with: "-")
            if prefix.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
                return prefix
            }
        }
        let attrs = (try? FileManager.default.attributesOfItem(atPath: evidence.fileURL.path)) ?? [:]
        let mtime = (attrs[.modificationDate] as? Date) ?? Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: mtime)
    }

    private func computeDestination(
        sourceURL: URL,
        watchDir: URL,
        category: CategorySpec,
        proposedBaseName: String?
    ) -> URL {
        let ext = sourceURL.pathExtension
        let finalName: String
        if let base = proposedBaseName, !base.isEmpty {
            let cleanedBase = stripDuplicateExtension(base, ext: ext)
            finalName = ext.isEmpty ? cleanedBase : "\(cleanedBase).\(ext)"
        } else {
            finalName = sourceURL.lastPathComponent
        }

        let targetDir: URL
        switch config.mode {
        case .tags:
            targetDir = sourceURL.deletingLastPathComponent()
        case .folders, .both:
            if category.id == "other" && !config.moveReview {
                targetDir = sourceURL.deletingLastPathComponent()
            } else {
                targetDir = watchDir.appendingPathComponent(category.displayName, isDirectory: true)
            }
        }

        let candidate = targetDir.appendingPathComponent(finalName)
        if candidate.standardizedFileURL == sourceURL.standardizedFileURL {
            return sourceURL
        }
        return uniqueDestinationURL(for: candidate)
    }

    private func stripDuplicateExtension(_ baseName: String, ext: String) -> String {
        guard !ext.isEmpty else { return baseName }
        let suffix = ".\(ext.lowercased())"
        if baseName.lowercased().hasSuffix(suffix) {
            return String(baseName.dropLast(suffix.count))
        }
        return baseName
    }

    public static func sanitizeBaseName(_ raw: String) -> String {
        let replaced = raw.replacingOccurrences(of: #"[^A-Za-z0-9._-]+"#, with: "_", options: .regularExpression)
        let collapsed = replaced.replacingOccurrences(of: #"_+"#, with: "_", options: .regularExpression)
        return collapsed.trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
    }

    public func uniqueDestinationURL(for candidate: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        let dir = candidate.deletingLastPathComponent()
        let stem = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        for index in 2...999 {
            let name = ext.isEmpty ? "\(stem)_\(index)" : "\(stem)_\(index).\(ext)"
            let next = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: next.path) {
                return next
            }
        }
        return dir.appendingPathComponent("\(stem)_\(UUID().uuidString.prefix(6)).\(ext)")
    }
}
