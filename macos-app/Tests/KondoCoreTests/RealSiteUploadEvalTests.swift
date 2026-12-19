import Foundation
@testable import KondoCore
import Testing

private enum ExpectedPanelOutcome: Equatable, Sendable {
    case abstain
    case categoryTag(String)
    case focusedTop(String)
    case focusedAny
}

private struct RealSiteEvalCase: Sendable {
    let id: String
    let site: String
    let context: UploadContext
    let expectedCategories: [String]
    let expectedOutcome: ExpectedPanelOutcome
    let mustInclude: [String]
    let mustExclude: [String]

    init(
        id: String,
        site: String,
        context: UploadContext,
        expectedCategories: [String],
        expectedOutcome: ExpectedPanelOutcome,
        mustInclude: [String] = [],
        mustExclude: [String] = []
    ) {
        self.id = id
        self.site = site
        self.context = context
        self.expectedCategories = expectedCategories
        self.expectedOutcome = expectedOutcome
        self.mustInclude = mustInclude
        self.mustExclude = mustExclude
    }
}

private func makeRealisticDownloadsFixture() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("kondo-realsite-eval-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let taggedFiles: [(name: String, tags: [String], color: TagColor, older: Bool)] = [
        ("Nayeem_Resume_Doe.pdf", ["Resumes"], .blue, true),
        ("Rahman_Nayeem_Resume_Sept.pdf", ["Resumes"], .blue, true),
        ("Nayeem_Rahman_Product_Manager.pdf", ["Resumes"], .blue, false),
        ("Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf", ["Resumes"], .blue, true),
        ("Aaru_Cover_Letter.pdf", ["Resumes"], .blue, false),
        ("Headshot_2026.jpg", ["Photos"], .purple, false),
        ("Passport_Style_Headshot.png", ["Photos"], .purple, false),
        ("Passport_Scan.pdf", ["Finance & Legal", "Sensitive"], .red, true),
        ("Drivers_License.jpg", ["Finance & Legal", "Sensitive"], .red, true),
        ("2025_W2_Form.pdf", ["Finance & Legal", "Sensitive"], .red, false),
        ("Uber_Receipt_Nov.pdf", ["Receipts & Bills"], .green, false),
        ("PGE_Utility_Bill.pdf", ["Receipts & Bills"], .green, false),
        ("Checkout_Bug_Screenshot.png", ["Screenshots"], .gray, false),
        ("Brand_Logo.svg", ["Design & Assets"], .purple, false),
        ("Customers_Export.csv", ["Data & Datasets"], .green, false),
    ]

    let oldDate = Date(timeIntervalSinceNow: -86400 * 150)
    for item in taggedFiles {
        let url = dir.appendingPathComponent(item.name)
        try Data("sample-\(item.name)".utf8).write(to: url)
        var colors: [String: TagColor] = [:]
        for tag in item.tags {
            colors[tag] = tag == "Sensitive" ? .red : item.color
        }
        try FinderTags.applyTags(item.tags, to: url, colors: colors)
        if item.older {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }
    }

    try SpotlightKeywords.applyKeywords(
        [DocumentType.passport.spotlightKeyword],
        to: dir.appendingPathComponent("Passport_Scan.pdf")
    )
    return dir
}

private let realSiteCorpus: [RealSiteEvalCase] = [
    RealSiteEvalCase(
        id: "state-dept-upload-your-photo",
        site: "opr.travel.state.gov",
        context: UploadContext(
            buttonLabel: "Upload Your Photo",
            windowTitle: "Online Passport Renewal - Upload Your Photo",
            appName: "Aside",
            nearbyText: "Upload a recent color photo that meets passport photo requirements.",
            pageURL: "https://opr.travel.state.gov/upload-photo"
        ),
        expectedCategories: ["photos"],
        expectedOutcome: .categoryTag("Photos"),
        mustInclude: ["Headshot_2026.jpg"],
        mustExclude: ["Passport_Scan.pdf"]
    ),
    RealSiteEvalCase(
        id: "state-dept-upload-passport-photo-button",
        site: "opr.travel.state.gov",
        context: UploadContext(
            buttonLabel: "Upload Passport Photo",
            windowTitle: "Online Passport Renewal - Upload Your Photo",
            appName: "Aside",
            nearbyText: "Select a 2x2 passport-style photo from your device.",
            pageURL: "https://opr.travel.state.gov/upload-photo"
        ),
        expectedCategories: ["photos"],
        expectedOutcome: .focusedTop("Passport_Style_Headshot.png"),
        mustInclude: ["Passport_Style_Headshot.png"],
        mustExclude: ["Passport_Scan.pdf"]
    ),
    RealSiteEvalCase(
        id: "state-dept-no-click-fallback-window-title",
        site: "opr.travel.state.gov",
        context: UploadContext(
            buttonLabel: "",
            windowTitle: "Online Passport Renewal - Upload Your Photo",
            appName: "Aside",
            nearbyText: "",
            pageURL: "https://opr.travel.state.gov/upload-photo"
        ),
        expectedCategories: ["photos"],
        expectedOutcome: .categoryTag("Photos"),
        mustInclude: ["Headshot_2026.jpg"],
        mustExclude: ["Passport_Scan.pdf"]
    ),
    RealSiteEvalCase(
        id: "stripe-identity-proof-of-identity",
        site: "verify.stripe.com",
        context: UploadContext(
            buttonLabel: "Choose File",
            windowTitle: "Verify your identity",
            appName: "Chrome",
            nearbyText: "Upload Proof of Identity. Acceptable documents: Passport, Driver's License, State ID.",
            pageURL: "https://verify.stripe.com/start/abc"
        ),
        expectedCategories: ["finance_tax"],
        expectedOutcome: .focusedAny,
        mustInclude: ["Passport_Scan.pdf", "Drivers_License.jpg"],
        mustExclude: ["2025_W2_Form.pdf"]
    ),
    RealSiteEvalCase(
        id: "chase-proof-of-address",
        site: "secure.chase.com",
        context: UploadContext(
            buttonLabel: "Upload",
            windowTitle: "Address Verification",
            appName: "Safari",
            nearbyText: "Proof of Address: Utility Bill, Bank Statement, or Lease Agreement",
            pageURL: "https://secure.chase.com/web/auth/verify"
        ),
        expectedCategories: ["receipts", "finance_tax"],
        expectedOutcome: .focusedAny,
        mustInclude: ["PGE_Utility_Bill.pdf"],
        mustExclude: ["Uber_Receipt_Nov.pdf"]
    ),
    RealSiteEvalCase(
        id: "adp-i9-work-authorization",
        site: "workforce.adp.com",
        context: UploadContext(
            buttonLabel: "Select file",
            windowTitle: "Onboarding - Form I-9",
            appName: "Chrome",
            nearbyText: "Work Authorization — Form I-9 verification documents",
            pageURL: "https://workforce.adp.com/onboarding/i9"
        ),
        expectedCategories: ["finance_tax"],
        expectedOutcome: .focusedAny,
        mustInclude: ["Passport_Scan.pdf", "Drivers_License.jpg"],
        mustExclude: ["2025_W2_Form.pdf"]
    ),
    RealSiteEvalCase(
        id: "ashby-typesafe-autofill-multifield",
        site: "jobs.ashbyhq.com",
        context: UploadContext(
            buttonLabel: "Upload file",
            windowTitle: "Developer Educator @ TypeSafe AI",
            appName: "Aside",
            nearbyText: "Autofill from resume Upload your resume here to autofill key application fields. Cover Letter Portfolio",
            pageURL: "https://jobs.ashbyhq.com/typesafe-ai/12345/application"
        ),
        expectedCategories: ["resumes"],
        expectedOutcome: .categoryTag("Resumes"),
        mustInclude: ["Nayeem_Rahman_Product_Manager.pdf", "Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf"]
    ),
    RealSiteEvalCase(
        id: "ashby-aaru-generic-attach",
        site: "jobs.ashbyhq.com",
        context: UploadContext(
            buttonLabel: "Attach",
            windowTitle: "Product Manager @ Aaru",
            appName: "Arc",
            pageURL: "https://jobs.ashbyhq.com/aaru/12345-product-manager/application"
        ),
        expectedCategories: ["resumes"],
        expectedOutcome: .focusedTop("Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf")
    ),
    RealSiteEvalCase(
        id: "ashby-aaru-upload-resume",
        site: "jobs.ashbyhq.com",
        context: UploadContext(
            buttonLabel: "Upload Resume",
            windowTitle: "Product Manager @ Aaru",
            appName: "Arc",
            pageURL: "https://jobs.ashbyhq.com/aaru/12345-product-manager/application"
        ),
        expectedCategories: ["resumes"],
        expectedOutcome: .focusedTop("Nayeem_Rahman_Aaru_Product_Manager_Artifacts.pdf"),
        mustExclude: ["Aaru_Cover_Letter.pdf"]
    ),
    RealSiteEvalCase(
        id: "greenhouse-stripe-upload-resume",
        site: "boards.greenhouse.io",
        context: UploadContext(
            buttonLabel: "Upload Resume",
            windowTitle: "Solutions Architect - Stripe",
            appName: "Chrome",
            pageURL: "https://boards.greenhouse.io/stripe/jobs/7654321"
        ),
        expectedCategories: ["resumes"],
        expectedOutcome: .categoryTag("Resumes"),
        mustInclude: ["Nayeem_Rahman_Product_Manager.pdf"],
        mustExclude: ["Aaru_Cover_Letter.pdf"]
    ),
    RealSiteEvalCase(
        id: "greenhouse-stripe-cover-letter",
        site: "boards.greenhouse.io",
        context: UploadContext(
            buttonLabel: "Upload Cover Letter",
            windowTitle: "Product Manager - Stripe",
            appName: "Chrome",
            pageURL: "https://boards.greenhouse.io/stripe/jobs/7654321"
        ),
        expectedCategories: ["resumes"],
        expectedOutcome: .categoryTag("Resumes"),
        mustInclude: ["Aaru_Cover_Letter.pdf"]
    ),
    RealSiteEvalCase(
        id: "lever-openai-attach-resume",
        site: "jobs.lever.co",
        context: UploadContext(
            buttonLabel: "ATTACH RESUME/CV",
            windowTitle: "OpenAI - Solutions Architect",
            appName: "Arc",
            pageURL: "https://jobs.lever.co/openai/abc-123/apply"
        ),
        expectedCategories: ["resumes"],
        expectedOutcome: .categoryTag("Resumes"),
        mustInclude: ["Nayeem_Rahman_Product_Manager.pdf"]
    ),
    RealSiteEvalCase(
        id: "linkedin-jobs-apply",
        site: "linkedin.com/jobs",
        context: UploadContext(
            buttonLabel: "Attach",
            windowTitle: "Senior PM | LinkedIn",
            appName: "Aside",
            pageURL: "https://www.linkedin.com/jobs/view/398471/"
        ),
        expectedCategories: ["resumes"],
        expectedOutcome: .categoryTag("Resumes"),
        mustInclude: ["Nayeem_Rahman_Product_Manager.pdf"]
    ),
    RealSiteEvalCase(
        id: "linkedin-feed-chat-resume-request",
        site: "linkedin.com/feed",
        context: UploadContext(
            buttonLabel: "Attach a file",
            windowTitle: "Feed | LinkedIn",
            appName: "Aside",
            nearbyText: "Attach an image Attach a file Send a GIF Photo of Alex Rivera",
            pageURL: "https://www.linkedin.com/feed/",
            conversationText: "Alex Rivera\nGreat profile photo!\nHey, could you send me your resume?"
        ),
        expectedCategories: ["resumes"],
        expectedOutcome: .categoryTag("Resumes"),
        mustInclude: ["Nayeem_Rahman_Product_Manager.pdf"],
        mustExclude: ["Headshot_2026.jpg"]
    ),
    RealSiteEvalCase(
        id: "linkedin-feed-chat-casual-abstain",
        site: "linkedin.com/feed",
        context: UploadContext(
            buttonLabel: "Attach a file",
            windowTitle: "Feed | LinkedIn",
            appName: "Aside",
            nearbyText: "Attach an image Attach a file Photo of Alex Rivera",
            pageURL: "https://www.linkedin.com/feed/",
            conversationText: "Alex Rivera\nGreat seeing your photo from the meetup! Let's catch up soon."
        ),
        expectedCategories: [],
        expectedOutcome: .abstain
    ),
    RealSiteEvalCase(
        id: "linkedin-messaging-explicit-image-button",
        site: "linkedin.com/messaging",
        context: UploadContext(
            buttonLabel: "Attach an image",
            windowTitle: "Messaging | LinkedIn",
            appName: "Aside",
            pageURL: "https://www.linkedin.com/messaging/thread/2-abc/"
        ),
        expectedCategories: ["photos"],
        expectedOutcome: .categoryTag("Photos"),
        mustInclude: ["Headshot_2026.jpg"]
    ),
    RealSiteEvalCase(
        id: "slack-dm-uber-receipt-request",
        site: "app.slack.com",
        context: UploadContext(
            buttonLabel: "Upload from your computer",
            windowTitle: "Slack | finance-team",
            appName: "Slack",
            pageURL: "https://app.slack.com/client/T123/D456",
            conversationText: "Maya\nCan you drop the Uber receipt so I can reimburse you?"
        ),
        expectedCategories: ["receipts"],
        expectedOutcome: .categoryTag("Receipts & Bills"),
        mustInclude: ["Uber_Receipt_Nov.pdf"]
    ),
    RealSiteEvalCase(
        id: "discord-casual-chat-abstain",
        site: "discord.com",
        context: UploadContext(
            buttonLabel: "Upload a File",
            windowTitle: "Discord | #general",
            appName: "Discord",
            pageURL: "https://discord.com/channels/1/2",
            conversationText: "Sam\nNice screenshot earlier, see you tomorrow!"
        ),
        expectedCategories: [],
        expectedOutcome: .abstain
    ),
    RealSiteEvalCase(
        id: "gmail-sensitive-w2-abstain",
        site: "mail.google.com",
        context: UploadContext(
            buttonLabel: "Attach files",
            windowTitle: "Inbox - Gmail",
            appName: "Chrome",
            pageURL: "https://mail.google.com/mail/u/0/#inbox/abc",
            conversationText: "CPA\nCan you send me your W-2?"
        ),
        expectedCategories: [],
        expectedOutcome: .abstain
    ),
    RealSiteEvalCase(
        id: "chatgpt-generic-plus-abstain",
        site: "chatgpt.com",
        context: UploadContext(
            buttonLabel: "Upload from computer",
            windowTitle: "ChatGPT",
            appName: "ChatGPT",
            pageURL: "https://chatgpt.com/c/123",
            conversationText: "Can you summarize this for me?"
        ),
        expectedCategories: [],
        expectedOutcome: .abstain
    ),
    RealSiteEvalCase(
        id: "ramp-upload-receipt",
        site: "app.ramp.com",
        context: UploadContext(
            buttonLabel: "Upload receipt",
            windowTitle: "Transactions - Ramp",
            appName: "Chrome",
            pageURL: "https://app.ramp.com/expenses/transactions"
        ),
        expectedCategories: ["receipts"],
        expectedOutcome: .categoryTag("Receipts & Bills"),
        mustInclude: ["Uber_Receipt_Nov.pdf"]
    ),
    RealSiteEvalCase(
        id: "turbotax-upload-w2",
        site: "turbotax.intuit.com",
        context: UploadContext(
            buttonLabel: "Upload your W-2",
            windowTitle: "Wages & Income - TurboTax",
            appName: "Chrome",
            pageURL: "https://turbotax.intuit.com/income/w2"
        ),
        expectedCategories: ["finance_tax"],
        expectedOutcome: .focusedTop("2025_W2_Form.pdf"),
        mustExclude: ["Passport_Scan.pdf"]
    ),
    RealSiteEvalCase(
        id: "irs-tax-portal-profile-photo-trap",
        site: "irs.gov",
        context: UploadContext(
            buttonLabel: "Upload Profile Photo",
            windowTitle: "Tax Portal - W-2 & 1099",
            appName: "Safari",
            nearbyText: "Update your account avatar photo.",
            pageURL: "https://irs.gov/account/profile"
        ),
        expectedCategories: ["photos"],
        expectedOutcome: .categoryTag("Photos"),
        mustInclude: ["Headshot_2026.jpg"],
        mustExclude: ["2025_W2_Form.pdf"]
    ),
    RealSiteEvalCase(
        id: "shop-orders-1099-url-trap",
        site: "shop.example.com",
        context: UploadContext(
            buttonLabel: "Upload photo of damaged item",
            windowTitle: "Return Order #1099",
            appName: "Chrome",
            nearbyText: "Attach a photo of the damaged item.",
            pageURL: "https://shop.example.com/orders/1099/return"
        ),
        expectedCategories: ["photos"],
        expectedOutcome: .categoryTag("Photos"),
        mustInclude: ["Headshot_2026.jpg"],
        mustExclude: ["2025_W2_Form.pdf"]
    ),
    RealSiteEvalCase(
        id: "github-issue-screenshot",
        site: "github.com",
        context: UploadContext(
            buttonLabel: "Attach screenshot",
            windowTitle: "New Issue · kondo",
            appName: "Arc",
            pageURL: "https://github.com/nayeemrahman13/Kondo/issues/new"
        ),
        expectedCategories: ["screenshots"],
        expectedOutcome: .categoryTag("Screenshots"),
        mustInclude: ["Checkout_Bug_Screenshot.png"]
    ),
    RealSiteEvalCase(
        id: "figma-upload-brand-logo",
        site: "figma.com",
        context: UploadContext(
            buttonLabel: "Upload brand logo",
            windowTitle: "Brand Kit - Figma",
            appName: "Figma",
            pageURL: "https://www.figma.com/file/abc/Brand-Kit"
        ),
        expectedCategories: ["design_assets"],
        expectedOutcome: .categoryTag("Design & Assets"),
        mustInclude: ["Brand_Logo.svg"]
    ),
    RealSiteEvalCase(
        id: "airtable-import-csv",
        site: "airtable.com",
        context: UploadContext(
            buttonLabel: "Import CSV",
            windowTitle: "CRM Base - Airtable",
            appName: "Chrome",
            pageURL: "https://airtable.com/app123/tbl456"
        ),
        expectedCategories: ["data_datasets"],
        expectedOutcome: .categoryTag("Data & Datasets"),
        mustInclude: ["Customers_Export.csv"]
    ),
]

private func verifyEvalCase(
    _ testCase: RealSiteEvalCase,
    prediction: UploadPrediction,
    config: KondoConfig
) {
    #expect(
        prediction.categoryIds == testCase.expectedCategories,
        "[\(testCase.id)] expected categories \(testCase.expectedCategories), got \(prediction.categoryIds) (source=\(prediction.source))"
    )
    let matchedNames = prediction.matchedFiles.map(\.name)
    for name in testCase.mustInclude {
        #expect(matchedNames.contains(name), "[\(testCase.id)] missing expected file \(name) in \(matchedNames)")
    }
    for name in testCase.mustExclude {
        #expect(!matchedNames.contains(name), "[\(testCase.id)] unexpectedly included \(name) in \(matchedNames)")
    }
    let strategy = prediction.openPanelFilterStrategy(context: testCase.context, config: config)
    switch testCase.expectedOutcome {
    case .abstain:
        #expect(strategy == nil, "[\(testCase.id)] expected abstain, got \(String(describing: strategy))")
    case .categoryTag(let expectedTag):
        #expect(strategy == .categoryTag(expectedTag), "[\(testCase.id)] expected .categoryTag(\(expectedTag)), got \(String(describing: strategy))")
    case .focusedTop(let expectedTop):
        if case .focusedFiles(let files) = strategy {
            #expect(files.first?.name == expectedTop, "[\(testCase.id)] expected focused top \(expectedTop), got \(files.map(\.name))")
        } else {
            Issue.record("[\(testCase.id)] expected .focusedFiles starting with \(expectedTop), got \(String(describing: strategy))")
        }
    case .focusedAny:
        if case .focusedFiles(let files) = strategy {
            #expect(!files.isEmpty, "[\(testCase.id)] expected non-empty .focusedFiles")
        } else {
            Issue.record("[\(testCase.id)] expected .focusedFiles, got \(String(describing: strategy))")
        }
    }
}

@Test func realSiteUploadEvalRules() async throws {
    let dir = try makeRealisticDownloadsFixture()
    defer { try? FileManager.default.removeItem(at: dir) }
    let config = KondoConfig()
    let catalog = FileCatalog(root: dir)

    for testCase in realSiteCorpus {
        let pred = await UploadPredictor.predict(
            context: testCase.context,
            watchDirectoryURL: dir,
            config: config,
            catalog: catalog
        )
        verifyEvalCase(testCase, prediction: pred, config: config)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"] != nil))
func realSiteUploadEvalLiveD1() async throws {
    let binary = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"]))
    let engine = LlamaServerEngine(
        modelsDirectory: KondoPaths.modelsDirectory,
        port: Int.random(in: 34000...38999),
        idleTimeoutSeconds: 10,
        binary: binary
    )
    let dir = try makeRealisticDownloadsFixture()
    defer { try? FileManager.default.removeItem(at: dir) }
    let config = KondoConfig()
    let catalog = FileCatalog(root: dir)

    // The whole corpus runs live, including the trap cases where tiers can disagree:
    // that disagreement is exactly what the arbitration scorecard below measures.
    for testCase in realSiteCorpus {
        let pred = await UploadPredictor.predict(
            context: testCase.context,
            watchDirectoryURL: dir,
            config: config,
            engine: engine,
            useModel: true,
            catalog: catalog
        )
        if testCase.id == "state-dept-upload-your-photo" {
            #expect(pred.categoryIds == ["photos"])
            #expect(!pred.matchedFiles.map(\.name).contains("Passport_Scan.pdf"))
            let strategy = pred.openPanelFilterStrategy(context: testCase.context, config: config)
            let validPhotoStrategy: Bool = switch strategy {
            case .categoryTag("Photos"): true
            case .focusedFiles(let files): files.first?.name == "Passport_Style_Headshot.png"
            default: false
            }
            #expect(validPhotoStrategy, "[state-dept-upload-your-photo] unexpected live strategy \(String(describing: strategy))")
        } else {
            verifyEvalCase(testCase, prediction: pred, config: config)
        }
    }
    await engine.shutdown()
}

/// The arbitration artifact: per-case rules-only vs model-assisted outcomes against the
/// expected labels. Decides with data whether any model call site can be replaced by
/// rules, and guards against the model making the corpus worse overall.
@Test(.enabled(if: ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"] != nil))
func rulesVsModelArbitrationScorecard() async throws {
    let binary = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"]))
    let engine = LlamaServerEngine(
        modelsDirectory: KondoPaths.modelsDirectory,
        port: Int.random(in: 34000...38999),
        idleTimeoutSeconds: 10,
        binary: binary
    )
    let dir = try makeRealisticDownloadsFixture()
    defer { try? FileManager.default.removeItem(at: dir) }
    let config = KondoConfig()
    let catalog = FileCatalog(root: dir)

    var bothCorrect = 0
    var rulesOnlyCorrect = 0
    var modelOnlyCorrect = 0
    var bothWrong = 0
    var disagreements: [String] = []

    for testCase in realSiteCorpus {
        let rulesPred = await UploadPredictor.predict(
            context: testCase.context, watchDirectoryURL: dir, config: config, catalog: catalog
        )
        let modelPred = await UploadPredictor.predict(
            context: testCase.context, watchDirectoryURL: dir, config: config,
            engine: engine, useModel: true, catalog: catalog
        )
        let rulesCorrect = rulesPred.categoryIds == testCase.expectedCategories
        let modelCorrect = modelPred.categoryIds == testCase.expectedCategories
        switch (rulesCorrect, modelCorrect) {
        case (true, true): bothCorrect += 1
        case (true, false):
            rulesOnlyCorrect += 1
            disagreements.append("\(testCase.id): rules right, model wrong (\(modelPred.categoryIds))")
        case (false, true):
            modelOnlyCorrect += 1
            disagreements.append("\(testCase.id): rules wrong (\(rulesPred.categoryIds)), model right")
        case (false, false):
            bothWrong += 1
            disagreements.append(
                "\(testCase.id): both wrong (rules \(rulesPred.categoryIds), model \(modelPred.categoryIds), expected \(testCase.expectedCategories))"
            )
        }
    }
    await engine.shutdown()

    let scorecard = """
    Rules-vs-model arbitration over \(realSiteCorpus.count) cases: \
    both correct \(bothCorrect), rules-only \(rulesOnlyCorrect), \
    model-only \(modelOnlyCorrect), both wrong \(bothWrong). \
    Disagreements: \(disagreements.isEmpty ? "none" : disagreements.joined(separator: " | "))
    """
    print(scorecard)

    // The model is only kept on this path because it adds signal; if it ever scores
    // below the rules on the corpus, that is the finding this harness exists to surface.
    let rulesCorrectTotal = bothCorrect + rulesOnlyCorrect
    let modelCorrectTotal = bothCorrect + modelOnlyCorrect
    #expect(
        modelCorrectTotal >= rulesCorrectTotal,
        "model-assisted correctness (\(modelCorrectTotal)) fell below rules-only (\(rulesCorrectTotal)). \(scorecard)"
    )
}
