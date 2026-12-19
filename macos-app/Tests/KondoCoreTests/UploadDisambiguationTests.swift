import Foundation
@testable import KondoCore
import Testing

private struct DisambiguationMockEngine: DecisionEngine {
    let handler: @Sendable (String, [String: SystemOneQuestion], [String]) async throws -> SystemOneResponse

    func decide(
        state: String,
        questions: [String: SystemOneQuestion],
        images: [String]
    ) async throws -> SystemOneResponse {
        try await handler(state, questions, images)
    }
}

private func makeUploadFixtureDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("kondo-disambig-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let resume = dir.appendingPathComponent("Nayeem_Resume_2026.pdf")
    let photo = dir.appendingPathComponent("IMG_4821.jpg")
    let w2 = dir.appendingPathComponent("2025_W2_Form.pdf")
    try Data("resume".utf8).write(to: resume)
    try Data("photo".utf8).write(to: photo)
    try Data("w2".utf8).write(to: w2)
    try FinderTags.applyTags(["Resumes"], to: resume, colors: ["Resumes": .blue])
    try FinderTags.applyTags(["Photos"], to: photo, colors: ["Photos": .purple])
    try FinderTags.applyTags(["Finance & Legal", "Sensitive"], to: w2, colors: ["Finance & Legal": .red, "Sensitive": .red])
    return dir
}

@Test func linkedInChatResumeRequestBeatsSiblingImageChrome() async throws {
    let dir = try makeUploadFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let context = UploadContext(
        buttonLabel: "Attach a file",
        windowTitle: "(1) Messaging | LinkedIn",
        appName: "Arc",
        nearbyText: "Attach an image Attach a file Send a GIF Photo of Alex Rivera",
        pageURL: "https://www.linkedin.com/messaging/thread/2-abc123/",
        conversationText: "Alex Rivera\nGreat profile photo!\nHey, could you send me your resume?"
    )

    // 1. Rules-only path
    let rulePred = await UploadPredictor.predict(context: context, watchDirectoryURL: dir)
    #expect(rulePred.categoryIds == ["resumes"])
    #expect(rulePred.tags == ["Resumes"])
    #expect(rulePred.matchedFiles.map(\.name) == ["Nayeem_Resume_2026.pdf"])

    // 2. d1-2B model path (verifies structured state + clear_request question + non-veto)
    let model = DisambiguationMockEngine { state, _, _ in
        #expect(state.contains("Clicked button: Attach a file"))
        #expect(state.contains("Recent messages (oldest to newest):"))
        #expect(state.contains("could you send me your resume?"))
        #expect(!state.contains("Attach an image"))
        return SystemOneResponse(answers: [
            "category": .init(choice: "resumes", confidence: 0.95),
            "document_type": .init(choice: "resume", confidence: 0.94),
            "paid": .init(noul: 0.01),
            "action": .init(choice: "none", confidence: 0.98),
        ])
    }
    let modelPred = await UploadPredictor.predict(
        context: context,
        watchDirectoryURL: dir,
        engine: model,
        useModel: true
    )
    #expect(modelPred.source == "d1-2B")
    #expect(modelPred.categoryIds == ["resumes"])
    #expect(modelPred.matchedFiles.map(\.name) == ["Nayeem_Resume_2026.pdf"])
}

@Test func linkedInChatAmbiguousContextAbstainsInsteadOfOpeningPhotos() async throws {
    let dir = try makeUploadFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let context = UploadContext(
        buttonLabel: "Attach a file",
        windowTitle: "(2) Messaging | LinkedIn",
        appName: "Chrome",
        nearbyText: "Attach an image Attach a file Photo of Alex Rivera",
        pageURL: "https://www.linkedin.com/messaging/thread/2-xyz/",
        conversationText: "Alex Rivera\nLoved your photo from the conference! Let's catch up soon."
    )

    // Rules-only abstains
    let rulePred = await UploadPredictor.predict(context: context, watchDirectoryURL: dir)
    #expect(rulePred.categoryIds.isEmpty)
    #expect(rulePred.matchedFiles.isEmpty)
    #expect(rulePred.source == "none")

    // d1-2B returning clear_request: false abstains
    let abstainingModel = DisambiguationMockEngine { _, _, _ in
        SystemOneResponse(answers: [
            "category": .init(choice: "other", confidence: 0.85),
            "document_type": .init(choice: "other", confidence: 0.92),
            "paid": .init(noul: 0.01),
            "action": .init(choice: "none", confidence: 0.99),
        ])
    }
    let modelPred = await UploadPredictor.predict(
        context: context,
        watchDirectoryURL: dir,
        engine: abstainingModel,
        useModel: true
    )
    #expect(modelPred.categoryIds.isEmpty)
    #expect(modelPred.matchedFiles.isEmpty)
    #expect(modelPred.source == "none")
}

@Test func linkedInChatConflictingRequestAbstains() async throws {
    let dir = try makeUploadFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let context = UploadContext(
        buttonLabel: "Attach a file",
        windowTitle: "Messaging | LinkedIn",
        appName: "Chrome",
        pageURL: "https://www.linkedin.com/messaging/thread/2-conflict/",
        conversationText: "Could you send me your resume and a headshot photo?"
    )

    let pred = await UploadPredictor.predict(context: context, watchDirectoryURL: dir)
    #expect(pred.categoryIds.isEmpty)
    #expect(pred.matchedFiles.isEmpty)
    #expect(pred.source == "none")
}

@Test func linkedInExplicitImageButtonStillOpensPhotos() async throws {
    let dir = try makeUploadFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let context = UploadContext(
        buttonLabel: "Attach an image",
        windowTitle: "Messaging | LinkedIn",
        appName: "Chrome",
        pageURL: "https://www.linkedin.com/messaging/thread/2-img/"
    )

    let pred = await UploadPredictor.predict(context: context, watchDirectoryURL: dir)
    #expect(pred.categoryIds == ["photos"])
    #expect(pred.tags == ["Photos"])
    #expect(pred.matchedFiles.map(\.name) == ["IMG_4821.jpg"])
}

@Test func linkedInJobsRemainsDedicatedResumeSurface() async throws {
    let dir = try makeUploadFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let context = UploadContext(
        buttonLabel: "Attach",
        windowTitle: "Staff Engineer | LinkedIn",
        appName: "Arc",
        pageURL: "https://www.linkedin.com/jobs/view/123456789/"
    )

    #expect(!context.isAmbiguousSurface)
    let pred = await UploadPredictor.predict(context: context, watchDirectoryURL: dir)
    #expect(pred.categoryIds == ["resumes"])
    #expect(pred.matchedFiles.map(\.name) == ["Nayeem_Resume_2026.pdf"])
}

@Test func linkedInFeedMiniChatDrawerHandlesResumeAndCasualChat() async throws {
    let dir = try makeUploadFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let resumeDrawer = UploadContext(
        buttonLabel: "Attach a file",
        windowTitle: "Feed | LinkedIn",
        appName: "Chrome",
        nearbyText: "Photo Video Write article",
        pageURL: "https://www.linkedin.com/feed/",
        conversationText: "Recruiter\nCan you share your resume here?"
    )
    let resumePred = await UploadPredictor.predict(context: resumeDrawer, watchDirectoryURL: dir)
    #expect(resumePred.categoryIds == ["resumes"])
    #expect(resumePred.matchedFiles.map(\.name) == ["Nayeem_Resume_2026.pdf"])

    let casualDrawer = UploadContext(
        buttonLabel: "Attach a file",
        windowTitle: "Feed | LinkedIn",
        appName: "Chrome",
        nearbyText: "Photo Video Write article",
        pageURL: "https://www.linkedin.com/feed/",
        conversationText: "Recruiter\nGreat chatting today!"
    )
    let casualPred = await UploadPredictor.predict(context: casualDrawer, watchDirectoryURL: dir)
    #expect(casualPred.categoryIds.isEmpty)
    #expect(casualPred.source == "none")
}

@Test func unknownSiteConflictingSiblingToolbarAbstains() async throws {
    let dir = try makeUploadFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let context = UploadContext(
        buttonLabel: "Attach",
        windowTitle: "Community Forum",
        appName: "Safari",
        nearbyText: "Photo Video GIF",
        pageURL: "https://example.com/forum/post/42"
    )

    let pred = await UploadPredictor.predict(context: context, watchDirectoryURL: dir)
    #expect(pred.categoryIds.isEmpty)
    #expect(pred.source == "none")
}

@Test func sensitiveDocumentsAreNotAutoSurfacedFromChat() async throws {
    let dir = try makeUploadFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let context = UploadContext(
        buttonLabel: "Attach a file",
        windowTitle: "Messaging | LinkedIn",
        appName: "Chrome",
        pageURL: "https://www.linkedin.com/messaging/thread/2-tax/",
        conversationText: "Can you send me your W-2?"
    )

    let rulePred = await UploadPredictor.predict(context: context, watchDirectoryURL: dir)
    #expect(rulePred.categoryIds.isEmpty)
    #expect(rulePred.matchedFiles.isEmpty)

    let model = DisambiguationMockEngine { _, _, _ in
        SystemOneResponse(answers: [
            "clear_request": .init(noul: 0.95),
            "category": .init(choice: "finance_tax", confidence: 0.94),
            "document_type": .init(choice: "w2", confidence: 0.94),
            "paid": .init(noul: 0.01),
            "action": .init(choice: "tax_relevant", confidence: 0.91),
        ])
    }
    let modelPred = await UploadPredictor.predict(
        context: context,
        watchDirectoryURL: dir,
        engine: model,
        useModel: true
    )
    #expect(modelPred.categoryIds.isEmpty)
    #expect(modelPred.matchedFiles.isEmpty)
}

@Test func d1AbstentionOverridesConversationRuleOnAmbiguousSurface() async throws {
    let dir = try makeUploadFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let context = UploadContext(
        buttonLabel: "Attach a file",
        windowTitle: "Messaging | LinkedIn",
        appName: "Chrome",
        pageURL: "https://www.linkedin.com/messaging/thread/2-abstain/",
        conversationText: "Please don't send your resume yet, send the other thing first."
    )

    let abstainingModel = DisambiguationMockEngine { _, _, _ in
        SystemOneResponse(answers: [
            "category": .init(choice: "other", confidence: 0.88),
            "document_type": .init(choice: "other", confidence: 0.90),
            "paid": .init(noul: 0.01),
            "action": .init(choice: "none", confidence: 0.95),
        ])
    }

    let pred = await UploadPredictor.predict(
        context: context,
        watchDirectoryURL: dir,
        engine: abstainingModel,
        useModel: true
    )
    #expect(pred.categoryIds.isEmpty)
    #expect(pred.source == "none")
}

@Test func conversationHintsBoostMatchingResumeVariant() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("kondo-resume-rank-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let frontend = dir.appendingPathComponent("Frontend_Resume.pdf")
    let backend = dir.appendingPathComponent("Backend_Resume.pdf")
    try Data("fe".utf8).write(to: frontend)
    try Data("be".utf8).write(to: backend)
    try FinderTags.applyTags(["Resumes"], to: frontend, colors: ["Resumes": .blue])
    try FinderTags.applyTags(["Resumes"], to: backend, colors: ["Resumes": .blue])

    let context = UploadContext(
        buttonLabel: "Attach a file",
        windowTitle: "Messaging | LinkedIn",
        appName: "Arc",
        pageURL: "https://www.linkedin.com/messaging/thread/2-backend/",
        conversationText: "Could you send your backend resume?"
    )

    let pred = await UploadPredictor.predict(context: context, watchDirectoryURL: dir)
    #expect(pred.categoryIds == ["resumes"])
    #expect(pred.matchedFiles.first?.name == "Backend_Resume.pdf")
}

@Test func uploadContextBackwardsCompatibleJSONDecode() throws {
    let legacyJSON = Data("""
    {
      "buttonLabel": "Attach a file",
      "windowTitle": "Messaging | LinkedIn",
      "appName": "Chrome",
      "nearbyText": "",
      "pageURL": "https://www.linkedin.com/messaging/",
      "allowedExtensions": []
    }
    """.utf8)
    let decoded = try JSONDecoder().decode(UploadContext.self, from: legacyJSON)
    #expect(decoded.buttonLabel == "Attach a file")
    #expect(decoded.conversationText == "")
    #expect(decoded.isGenericButtonLabel)
    #expect(decoded.isAmbiguousSurface)
}

@Test func conversationColumnBandHandlesDrawersMenusAndFullWindow() {
    // 1. LinkedIn floating mini-chat drawer (~336pt wide) locks tightly to the drawer column
    let drawer = UploadContext.conversationColumnBand(
        anchorMinX: 1080,
        sectionMinX: 1040,
        sectionWidth: 336,
        clickedIsMenu: false
    )
    #expect(drawer == UploadColumnBand(minX: 1016, maxX: 1400))

    // 2. Narrow '+' popover (~210pt wide) falls back to wide thread column so messages aren't clipped
    let narrowPopover = UploadContext.conversationColumnBand(
        anchorMinX: 400,
        sectionMinX: 390,
        sectionWidth: 210,
        clickedIsMenu: false
    )
    #expect(narrowPopover == UploadColumnBand(minX: 320, maxX: 1080))

    // 3. Explicit menu-item click falls back to wide thread column even if popover is >= 260pt
    let menuClick = UploadContext.conversationColumnBand(
        anchorMinX: 400,
        sectionMinX: 380,
        sectionWidth: 320,
        clickedIsMenu: true
    )
    #expect(menuClick == UploadColumnBand(minX: 320, maxX: 1080))

    // 4. Full-window container (> 950pt wide) falls back to anchor-based column
    let fullWindow = UploadContext.conversationColumnBand(
        anchorMinX: 400,
        sectionMinX: 0,
        sectionWidth: 1440,
        clickedIsMenu: false
    )
    #expect(fullWindow == UploadColumnBand(minX: 320, maxX: 1080))
}

@Test func desktopChatAndAIAppsAreAmbiguousSurfaces() {
    for app in ["Slack", "Discord", "Microsoft Teams", "ChatGPT", "Claude", "Messages", "WhatsApp"] {
        let ctx = UploadContext(buttonLabel: "Attach a file", appName: app)
        #expect(ctx.isAmbiguousSurface, "Expected \(app) to be recognized as an ambiguous surface")
    }
}

@Test func urlHintTokensExtractsCompanySlugAndDropsBoilerplate() {
    let ashby = UploadContext(pageURL: "https://jobs.ashbyhq.com/aaru/12345/application")
    #expect(ashby.urlHintTokens == ["aaru"])

    let ashbyRole = UploadContext(pageURL: "https://jobs.ashbyhq.com/aaru/12345-product-manager/application?utm_source=linkedin")
    #expect(ashbyRole.urlHintTokens == ["aaru", "product", "manager"])

    let linkedInJob = UploadContext(pageURL: "https://www.linkedin.com/jobs/view/999/")
    #expect(linkedInJob.urlHintTokens.isEmpty)
}

@Test func aaruJobPageFocusesOlderAaruResumeOverNewerGenericResumes() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("kondo-aaru-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let aaru = dir.appendingPathComponent("Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf")
    let genericPM = dir.appendingPathComponent("Nayeem_Rahman_Product_Manager.pdf")
    let eve = dir.appendingPathComponent("Eve_Product_Leaning.pdf")
    let cover = dir.appendingPathComponent("Aaru_Cover_Letter.pdf")
    for url in [aaru, genericPM, eve, cover] {
        try Data("pdf".utf8).write(to: url)
        try FinderTags.applyTags(["Resumes"], to: url, colors: ["Resumes": .blue])
    }
    // Make the Aaru resume older than the generic resumes (matching the "Earlier" vs "Previous 30 Days" bug)
    let oldDate = Date(timeIntervalSinceNow: -86400 * 120)
    try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: aaru.path)

    // 1. Generic "Attach" button on Aaru Ashby application page
    let genericCtx = UploadContext(
        buttonLabel: "Attach",
        windowTitle: "Product Manager",
        appName: "Arc",
        pageURL: "https://jobs.ashbyhq.com/aaru/12345-product-manager/application"
    )
    let genericPred = await UploadPredictor.predict(context: genericCtx, watchDirectoryURL: dir)
    #expect(genericPred.matchedFiles.first?.name == "Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf")
    #expect(genericPred.focusedMatches?.map(\.name) == ["Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf"])

    // 2. Explicit "Upload Resume" button (must NOT drop tagged resume whose filename omits "resume", and must exclude cover letter)
    let explicitCtx = UploadContext(
        buttonLabel: "Upload Resume",
        windowTitle: "Product Manager",
        appName: "Arc",
        pageURL: "https://jobs.ashbyhq.com/aaru/12345-product-manager/application"
    )
    let explicitPred = await UploadPredictor.predict(context: explicitCtx, watchDirectoryURL: dir)
    #expect(!explicitPred.matchedFiles.map(\.name).contains("Aaru_Cover_Letter.pdf"))
    #expect(explicitPred.matchedFiles.first?.name == "Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf")
    #expect(explicitPred.focusedMatches?.map(\.name) == ["Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf"])
}

@Test func genericJobPageWithoutCompanyMatchDoesNotOverFocus() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("kondo-generic-job-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    for name in ["Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf", "Nayeem_Rahman_Product_Manager.pdf", "Eve_Product_Leaning.pdf"] {
        let url = dir.appendingPathComponent(name)
        try Data("pdf".utf8).write(to: url)
        try FinderTags.applyTags(["Resumes"], to: url, colors: ["Resumes": .blue])
    }

    let ctx = UploadContext(
        buttonLabel: "Attach",
        windowTitle: "Apply",
        appName: "Arc",
        pageURL: "https://boards.greenhouse.io/othercompany/jobs/99999"
    )
    let pred = await UploadPredictor.predict(context: ctx, watchDirectoryURL: dir)
    #expect(pred.matchedFiles.count == 3)
    #expect(pred.focusedMatches == nil)
}

@Test func singleContainingRootScopesOnlyWhenMatchesShareOneFolder() {
    let downloads = URL(fileURLWithPath: "/Users/test/Downloads", isDirectory: true)
    let desktop = URL(fileURLWithPath: "/Users/test/Desktop", isDirectory: true)
    let working = URL(fileURLWithPath: "/Users/test/Documents/Resumes", isDirectory: true)
    let roots = [downloads, desktop, working]

    let dl1 = MatchedFile(path: "/Users/test/Downloads/Aaru_Resume.pdf", name: "Aaru_Resume.pdf", tags: ["Resumes"], modifiedTimestamp: 1, matchScore: 10)
    let dl2 = MatchedFile(path: "/Users/test/Downloads/Sub/PM_Resume.pdf", name: "PM_Resume.pdf", tags: ["Resumes"], modifiedTimestamp: 2, matchScore: 6)
    let desk1 = MatchedFile(path: "/Users/test/Desktop/Other_Resume.pdf", name: "Other_Resume.pdf", tags: ["Resumes"], modifiedTimestamp: 3, matchScore: 6)

    #expect(UploadPrediction.singleContainingRoot(for: [dl1, dl2], roots: roots) == downloads)
    #expect(UploadPrediction.singleContainingRoot(for: [desk1], roots: roots) == desktop)
    #expect(UploadPrediction.singleContainingRoot(for: [dl1, desk1], roots: roots) == nil)
}

@Test func ashbyMultiFieldFormPreservesAllTaggedResumesAndUsesCategoryTagStrategy() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("kondo-ashby-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let olderNames = [
        "Nayeem_Resume_Doe.pdf",
        "Rahman_Nayeem_Resume_Sept.pdf",
        "Rahman_Nayeem_Resume_Sept26.pdf",
    ]
    let newerNames = [
        "Nayeem_Rahman_Product_Manager.pdf",
        "Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf",
    ]
    let oldDate = Date(timeIntervalSinceNow: -86400 * 180)
    for name in olderNames + newerNames {
        let url = dir.appendingPathComponent(name)
        try Data("pdf".utf8).write(to: url)
        try FinderTags.applyTags(["Resumes"], to: url, colors: ["Resumes": .blue])
        if olderNames.contains(name) {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }
    }

    let ctx = UploadContext(
        buttonLabel: "Upload file",
        windowTitle: "Developer Educator @ TypeSafe AI",
        appName: "Aside",
        nearbyText: "Autofill from resume Upload your resume here to autofill key application fields. Cover Letter Portfolio",
        pageURL: "https://jobs.ashbyhq.com/typesafe-ai/12345/application"
    )

    let pred = await UploadPredictor.predict(context: ctx, watchDirectoryURL: dir)
    #expect(pred.matchedFiles.count == 5)
    #expect(pred.matchedFiles.map(\.name).contains("Nayeem_Rahman_Product_Manager.pdf"))
    #expect(pred.matchedFiles.map(\.name).contains("Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf"))
    #expect(pred.focusedMatches == nil)
    #expect(pred.openPanelFilterStrategy(context: ctx, config: KondoConfig()) == .categoryTag("Resumes"))
}

@Test func openPanelFilterStrategyNarrowsOnlyForPositiveEvidenceOrStrictConstraints() {
    let config = KondoConfig()
    let tagged1 = MatchedFile(path: "/Downloads/Resume_A.pdf", name: "Resume_A.pdf", tags: ["Resumes"], modifiedTimestamp: 2, matchScore: 4.0)
    let tagged2 = MatchedFile(path: "/Downloads/Resume_B.pdf", name: "Resume_B.pdf", tags: ["Resumes"], modifiedTimestamp: 1, matchScore: 4.0)
    let untagged = MatchedFile(path: "/Desktop/Resume_C.pdf", name: "Resume_C.pdf", tags: [], modifiedTimestamp: 3, matchScore: 4.0)
    let winner = MatchedFile(path: "/Downloads/Aaru_PM.pdf", name: "Aaru_PM.pdf", tags: ["Resumes"], modifiedTimestamp: 1, matchScore: 10.0)

    // 1. Clear company/context winner -> focusedFiles([winner])
    let aaruPred = UploadPrediction(categoryIds: ["resumes"], tags: ["Resumes"], confidence: 0.9, source: "rule", matchedFiles: [winner, tagged1], evidenceOrigin: .button)
    #expect(aaruPred.openPanelFilterStrategy(context: UploadContext(buttonLabel: "Upload Resume"), config: config) == .focusedFiles([winner]))

    // 2. Normal "Upload Resume" with no single winner (even with 1 extra untagged file alongside tagged resumes) -> categoryTag("Resumes")
    let normalResumePred = UploadPrediction(categoryIds: ["resumes"], tags: ["Resumes"], documentTypes: [.resume], confidence: 0.95, source: "rule", matchedFiles: [tagged1, tagged2, untagged], evidenceOrigin: .button)
    #expect(normalResumePred.openPanelFilterStrategy(context: UploadContext(buttonLabel: "Upload Resume"), config: config) == .categoryTag("Resumes"))

    // 3. Strict sensitive KYC requirement (Proof of Identity) -> focusedFiles
    let passport = MatchedFile(path: "/Downloads/Passport.pdf", name: "Passport.pdf", tags: ["Finance & Legal"], modifiedTimestamp: 1, matchScore: 6.0)
    let license = MatchedFile(path: "/Downloads/License.jpg", name: "License.jpg", tags: ["Finance & Legal"], modifiedTimestamp: 1, matchScore: 6.0)
    let kycPred = UploadPrediction(categoryIds: ["finance_tax"], tags: ["Finance & Legal"], displayLabel: "Proof of Identity", documentTypes: [.passport, .driversLicense], confidence: 0.95, source: "requirement", matchedFiles: [passport, license])
    #expect(kycPred.openPanelFilterStrategy(context: UploadContext(buttonLabel: "Choose File"), config: config) == .focusedFiles([passport, license]))

    // 4. d1-2B Proof of payment -> focusedFiles
    let receipt = MatchedFile(path: "/Downloads/Receipt.pdf", name: "Receipt.pdf", tags: ["Receipts & Bills"], modifiedTimestamp: 1, matchScore: 8.0)
    let paymentPred = UploadPrediction(categoryIds: ["receipts"], tags: ["Receipts & Bills"], displayLabel: "Proof of payment", confidence: 0.94, source: "d1-2B", matchedFiles: [receipt])
    #expect(paymentPred.openPanelFilterStrategy(context: UploadContext(buttonLabel: "Upload"), config: config) == .focusedFiles([receipt]))

    // 5. Explicit extension constraint -> focusedFiles
    #expect(normalResumePred.openPanelFilterStrategy(context: UploadContext(buttonLabel: "Upload Resume", allowedExtensions: ["pdf"]), config: config) == .focusedFiles([tagged1, tagged2, untagged]))

    // 6. Untagged-only matches (e.g. before user tags files) -> focusedFiles so tag:Resumes isn't empty
    let untaggedPred = UploadPrediction(categoryIds: ["resumes"], tags: ["Resumes"], confidence: 0.9, source: "rule", matchedFiles: [untagged], evidenceOrigin: .button)
    #expect(untaggedPred.openPanelFilterStrategy(context: UploadContext(buttonLabel: "Upload Resume"), config: config) == .focusedFiles([untagged]))
}



