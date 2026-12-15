import Foundation
@testable import KondoCore
import Testing

private struct MockEngine: DecisionEngine {
    let handler: @Sendable (String, [String: SystemOneQuestion], [String]) -> SystemOneResponse

    func decide(
        state: String,
        questions: [String: SystemOneQuestion],
        images: [String]
    ) async throws -> SystemOneResponse {
        handler(state, questions, images)
    }
}

private func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("kondo-action-rerank-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test func actionObligationDetectionRespectsCalibrationAndGuards() {
    // 1. Unpaid invoice -> needsAction, NOT reimbursable
    let unpaidResp = SystemOneResponse(answers: [
        "needs_action": .init(value: true, noul: 0.91),
        "obligation": .init(choice: "reimbursable", confidence: 0.92),
        "paid": .init(noul: 0.08),
    ])
    #expect(ActionObligation.detect(from: unpaidResp, category: "receipts", documentType: .receipt) == [.needsAction])

    // 2. Paid business receipt -> reimbursable, NOT needsAction (paid suppresses receipt needsAction)
    let paidReceiptResp = SystemOneResponse(answers: [
        "needs_action": .init(value: true, noul: 0.88),
        "obligation": .init(choice: "reimbursable", confidence: 0.94),
        "paid": .init(noul: 0.96),
    ])
    #expect(ActionObligation.detect(from: paidReceiptResp, category: "receipts", documentType: .receipt) == [.reimbursable])

    // 3. Unsigned contract -> needsAction; below threshold -> empty
    let unsignedResp = SystemOneResponse(answers: [
        "needs_action": .init(value: true, noul: 0.85),
        "obligation": .init(choice: "none", confidence: 0.90),
    ])
    #expect(ActionObligation.detect(from: unsignedResp, category: "finance_tax", documentType: nil) == [.needsAction])
    #expect(ActionObligation.detect(from: unsignedResp, category: "photos", documentType: nil).isEmpty)

    let lowConfResp = SystemOneResponse(answers: [
        "needs_action": .init(value: true, noul: 0.72),
        "obligation": .init(choice: "tax_relevant", confidence: 0.75),
    ])
    #expect(ActionObligation.detect(from: lowConfResp, category: "documents", documentType: nil).isEmpty)

    // 4. Deterministic W-2 / 1099 always gets taxRelevant even if obligation wasn't returned
    let taxDocResp = SystemOneResponse(answers: [:])
    #expect(ActionObligation.detect(from: taxDocResp, category: "finance_tax", documentType: .w2) == [.taxRelevant])
    #expect(ActionObligation.detect(from: taxDocResp, category: "finance_tax", documentType: .tax1099) == [.taxRelevant])
}

@Test func actionFinderTagsAreOptInAndConfigMigrates() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    // Backward-compatible config migration without tagActions key
    let defaultConfig = KondoConfig(watchDirectoryPath: dir.path, mode: .tags)
    #expect(defaultConfig.tagActions == false)
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(defaultConfig)) as? [String: Any])
    json.removeValue(forKey: "tagActions")
    let migrated = try JSONDecoder().decode(KondoConfig.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(migrated.tagActions == false)

    let contract = dir.appendingPathComponent("NDA_Acme_Unsigned.txt")
    try Data("Please sign and return this NDA by Friday.".utf8).write(to: contract)

    let engine = MockEngine { _, _, _ in
        SystemOneResponse(answers: [
            "category": .init(choice: "finance_tax", confidence: 0.95, probabilities: ["finance_tax": 0.95]),
            "is_sensitive": .init(confidence: 0.90, value: false),
            "needs_action": .init(value: true, noul: 0.93),
            "obligation": .init(choice: "none", confidence: 0.92),
        ])
    }

    // Default (tagActions == false): actions detected on plan, not applied as Finder tags
    let optOutPlan = try await FileOrganizer(config: defaultConfig).plan(for: contract, in: dir, engine: engine)
    #expect(optOutPlan.actions == [.needsAction])
    #expect(!optOutPlan.tags.contains("Needs Action"))

    // Opt-in (tagActions == true): action tags added with configured color
    let optInConfig = KondoConfig(watchDirectoryPath: dir.path, mode: .tags, tagActions: true)
    let optInPlan = try await FileOrganizer(config: optInConfig).plan(for: contract, in: dir, engine: engine)
    #expect(optInPlan.actions == [.needsAction])
    #expect(optInPlan.tags.contains("Needs Action"))
    #expect(optInConfig.tagColorsMap["Needs Action"] == .orange)
}

@Test func actionSignalsAreSearchableAndRespectIntent() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let contract = dir.appendingPathComponent("Agreement.txt")
    let receipt = dir.appendingPathComponent("Hotel_Stay.txt")
    let taxForm = dir.appendingPathComponent("Annual_Form.txt")
    try Data("Please sign this vendor agreement before next week.".utf8).write(to: contract)
    try Data("Paid hotel receipt for client travel.".utf8).write(to: receipt)
    try Data("IRS Form 1099-NEC tax statement.".utf8).write(to: taxForm)

    let catalog = FileCatalog(root: dir)
    let engine = MockEngine { state, questions, _ in
        if questions["action"] != nil {
            if state.lowercased().contains("sign") {
                return SystemOneResponse(answers: [
                    "category": .init(choice: "other", confidence: 0.4),
                    "document_type": .init(choice: "other", confidence: 0.4),
                    "paid": .init(noul: 0.05),
                    "action": .init(choice: "needs_action", confidence: 0.94),
                ])
            }
            return SystemOneResponse(answers: [:])
        }
        if state.contains("Agreement.txt") {
            return SystemOneResponse(answers: [
                "category": .init(choice: "finance_tax", confidence: 0.92),
                "is_sensitive": .init(noul: 0.10),
                "needs_action": .init(value: true, noul: 0.95),
                "obligation": .init(choice: "none", confidence: 0.90),
            ])
        }
        if state.contains("Hotel_Stay.txt") {
            return SystemOneResponse(answers: [
                "category": .init(choice: "receipts", confidence: 0.95),
                "document_type": .init(choice: "receipt", confidence: 0.93),
                "paid": .init(noul: 0.97),
                "is_sensitive": .init(noul: 0.05),
                "needs_action": .init(value: false, noul: 0.05),
                "obligation": .init(choice: "reimbursable", confidence: 0.94),
            ])
        }
        return SystemOneResponse(answers: [
            "category": .init(choice: "finance_tax", confidence: 0.96),
            "document_type": .init(choice: "tax_1099", confidence: 0.95),
            "is_sensitive": .init(noul: 0.92),
            "needs_action": .init(value: false, noul: 0.05),
            "obligation": .init(choice: "tax_relevant", confidence: 0.96),
        ])
    }

    for file in await catalog.snapshot() {
        try await catalog.indexFile(file, config: KondoConfig(), engine: engine)
    }

    let files = await catalog.snapshot()
    #expect(FileSearch("unsigned").results(in: files).map(\.name) == ["Agreement.txt"])
    #expect(FileSearch("ready to expense").results(in: files).map(\.name) == ["Hotel_Stay.txt"])
    #expect(FileSearch("tax relevant").results(in: files).map(\.name) == ["Annual_Form.txt"])
    #expect(FileSearch("tax").results(in: files).first?.name == "Annual_Form.txt")

    let intent = try #require(await DocumentIntent.interpret("contracts I need to sign", config: KondoConfig(), engine: engine))
    #expect(intent.wantedAction == .needsAction)
    #expect(FileSearch("contracts I need to sign").results(in: files, intent: intent).map(\.name) == ["Agreement.txt"])
}

@Test func candidateRerankerImprovesSearchAndUploadRankingAndRedactsSensitive() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let generalResume = dir.appendingPathComponent("Resume_2025.txt")
    let backendResume = dir.appendingPathComponent("Resume_2026.txt")
    let secretFile = dir.appendingPathComponent("Sensitive_Resume_2026.txt")
    try Data("Frontend React designer portfolio and marketing experience.".utf8).write(to: generalResume)
    try Data("Distributed systems backend engineer in Rust, Go, and Swift.".utf8).write(to: backendResume)
    try Data("TOP_SECRET_SSN_999_00_1234 backend engineer".utf8).write(to: secretFile)

    // Make generalResume newer so lexical + mtime tie-breaker favors it before reranking.
    let now = Date()
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: generalResume.path)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: backendResume.path)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-7200)], ofItemAtPath: secretFile.path)

    for url in [generalResume, backendResume, secretFile] {
        try FinderTags.applyTags(["Resumes"], to: url, colors: ["Resumes": .blue])
    }

    let catalog = FileCatalog(root: dir)
    let indexEngine = MockEngine { state, _, _ in
        SystemOneResponse(answers: [
            "category": .init(choice: "resumes", confidence: 0.95),
            "document_type": .init(choice: "resume", confidence: 0.94),
            "is_sensitive": .init(noul: state.contains("Sensitive_Resume_2026") ? 0.99 : 0.02),
        ])
    }
    for file in await catalog.snapshot() {
        try await catalog.indexFile(file, config: KondoConfig(), engine: indexEngine)
    }

    let files = await catalog.snapshot()
    let lexicalOrder = FileSearch("resume").results(in: files)
    #expect(lexicalOrder.first?.name == "Resume_2025.txt")

    let rerankEngine = MockEngine { state, questions, _ in
        // Sensitive file snippet must NOT be leaked when allowSensitiveContent == false
        #expect(!state.contains("TOP_SECRET_SSN_999_00_1234"))
        #expect(questions["best"] == nil)
        if questions["cand_0"] != nil {
            var answers: [String: SystemOneAnswer] = [:]
            for (idx, line) in state.split(separator: "\n").filter({ $0.hasPrefix("[cand_") }).enumerated() {
                let isBackend = line.contains("Resume_2026.txt")
                answers["cand_\(idx)"] = .init(score: isBackend ? 4.0 : 1.0)
            }
            return SystemOneResponse(answers: answers)
        }
        return SystemOneResponse(answers: [:])
    }

    let scores = await CandidateReranker.rerank(
        query: "backend distributed systems resume",
        candidates: lexicalOrder,
        engine: rerankEngine,
        allowSensitiveContent: false
    )
    let reranked = FileSearch("resume").results(in: files, rerankScores: scores)
    #expect(reranked.first?.name == "Resume_2026.txt")

    // UploadPredictor with useModel: true also applies reranking
    let uploadPred = await UploadPredictor.predict(
        context: UploadContext(
            buttonLabel: "Upload Resume",
            windowTitle: "Backend Engineer Application",
            appName: "Chrome"
        ),
        watchDirectoryURL: dir,
        engine: rerankEngine,
        useModel: true,
        catalog: catalog
    )
    #expect(uploadPred.matchedFiles.first?.name == "Resume_2026.txt")

    // Graceful no-op when engine returns no rerank keys
    let emptyRerank = await CandidateReranker.rerank(
        query: "backend resume",
        candidates: lexicalOrder,
        engine: MockEngine { _, _, _ in SystemOneResponse(answers: [:]) }
    )
    #expect(emptyRerank.isEmpty)
}

@Test func finderTagsRemoveTagsPreservesOtherTagsAndColors() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let file = dir.appendingPathComponent("Invoice_Acme.pdf")
    try Data("invoice".utf8).write(to: file)

    try FinderTags.applyTags(
        ["Receipts & Bills", "Needs Action", "Sensitive"],
        to: file,
        colors: ["Receipts & Bills": .green, "Needs Action": .orange, "Sensitive": .red]
    )

    let after = try FinderTags.removeTags(["needs action"], from: file)
    #expect(FinderTags.readTagNames(at: file) == ["Receipts & Bills", "Sensitive"])
    #expect(after.contains("Receipts & Bills\n2"))
    #expect(after.contains("Sensitive\n6"))

    // Removing a tag that isn't present is a clean no-op
    let unchanged = try FinderTags.removeTags(["Ready to Expense"], from: file)
    #expect(unchanged == after)
}

@Test func defaultMaxTagsCapsPrimaryCategoryAtOneWhileKeepingStatusTags() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let config = KondoConfig(watchDirectoryPath: dir.path, mode: .tags, tagSensitive: true, tagActions: true)
    #expect(config.maxTags == 1)

    let file = dir.appendingPathComponent("Unsigned_Tax_Agreement.txt")
    try Data("Please sign this tax agreement before April 15.".utf8).write(to: file)

    let engine = MockEngine { _, questions, _ in
        if questions["category"] != nil {
            return SystemOneResponse(answers: [
                "category": .init(
                    choice: "finance_tax",
                    confidence: 0.92,
                    probabilities: ["finance_tax": 0.92, "documents": 0.78, "receipts": 0.65]
                ),
                "is_sensitive": .init(confidence: 0.94, value: true),
                "document_type": .init(choice: "other", confidence: 0.85),
                "paid": .init(noul: 0.04),
            ])
        }
        return SystemOneResponse(answers: [
            "needs_action": .init(value: true, noul: 0.93),
            "obligation": .init(choice: "tax_relevant", confidence: 0.91),
        ])
    }

    let plan = try await FileOrganizer(config: config).plan(for: file, in: dir, engine: engine)
    #expect(plan.tags.contains("Finance & Legal"))
    #expect(!plan.tags.contains("Documents"))
    #expect(!plan.tags.contains("Receipts & Bills"))
    #expect(plan.tags.contains("Sensitive"))
    #expect(plan.tags.contains("Needs Action"))
    #expect(plan.tags.contains("Tax Relevant"))
}
