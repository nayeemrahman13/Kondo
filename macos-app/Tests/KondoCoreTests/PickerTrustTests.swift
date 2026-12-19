import Foundation
@testable import KondoCore
import Testing

// MARK: - Abstention: knowing when not to filter

@Test func weakWindowTitleOriginAbstainsWithoutCorroboration() {
    let config = KondoConfig()
    // The "irrelevant filter" case: an incidental word in a page title produces a category,
    // but no matched file's name has anything to do with that context.
    let pred = UploadPrediction(
        categoryIds: ["documents"],
        tags: ["Documents"],
        confidence: 0.84,
        source: "rule",
        matchedFiles: [
            MatchedFile(path: "/Downloads/Quarterly_Report.pdf", name: "Quarterly_Report.pdf",
                        tags: ["Documents"], modifiedTimestamp: 1, matchScore: 4)
        ],
        evidenceOrigin: .window
    )
    let ctx = UploadContext(windowTitle: "How to write a resume - Blog")
    #expect(pred.filterSuppressionReason(context: ctx, config: config) == .uncorroboratedContext)
    #expect(pred.openPanelFilterStrategy(context: ctx, config: config) == nil)
}

@Test func filenameCannotAuthorizeFiltering() {
    let config = KondoConfig()
    let pred = UploadPrediction(
        categoryIds: ["receipts"],
        tags: ["Receipts & Bills"],
        confidence: 0.88,
        source: "rule",
        matchedFiles: [
            MatchedFile(path: "/Downloads/Acme_Portal_Invoice.pdf", name: "Acme_Portal_Invoice.pdf",
                        tags: ["Receipts & Bills"], modifiedTimestamp: 1, matchScore: 4)
        ],
        evidenceOrigin: .url
    )
    let ctx = UploadContext(pageURL: "https://secure.acme.com/portal/invoice")
    #expect(pred.filterSuppressionReason(context: ctx, config: config) == .uncorroboratedContext)
    #expect(pred.openPanelFilterStrategy(context: ctx, config: config) == nil)
}

@Test func dedicatedJobBoardURLCannotAuthorizeFiltering() {
    let config = KondoConfig()
    let pred = UploadPrediction(
        categoryIds: ["resumes"],
        tags: ["Resumes"],
        confidence: 0.88,
        source: "rule",
        matchedFiles: [
            MatchedFile(path: "/Downloads/Product_Manager.pdf", name: "Product_Manager.pdf",
                        tags: ["Resumes"], modifiedTimestamp: 1, matchScore: 4)
        ],
        evidenceOrigin: .url
    )
    let ctx = UploadContext(buttonLabel: "Attach", pageURL: "https://www.linkedin.com/jobs/view/398471/")
    #expect(pred.filterSuppressionReason(context: ctx, config: config) == .uncorroboratedContext)
    #expect(pred.openPanelFilterStrategy(context: ctx, config: config) == nil)
}

@Test func lowConfidenceModelOutputNeedsCorroboration() {
    let config = KondoConfig()
    let pred = UploadPrediction(
        categoryIds: ["documents"],
        tags: ["Documents"],
        confidence: 0.55,
        source: "d1-2B",
        matchedFiles: [
            MatchedFile(path: "/Downloads/Notes.txt", name: "Notes.txt",
                        tags: ["Documents"], modifiedTimestamp: 1, matchScore: 4)
        ],
        evidenceOrigin: .model
    )
    let ctx = UploadContext(buttonLabel: "Upload")
    #expect(pred.filterSuppressionReason(context: ctx, config: config) == .uncorroboratedContext)
    #expect(pred.openPanelFilterStrategy(context: ctx, config: config) == nil)
}

// MARK: - The fresh-file valve

@Test func freshPlausibleFileBlocksTheFilter() {
    let config = KondoConfig()
    // A resume downloaded a minute ago, untagged and excluded by the matched set: the one
    // file the user is most likely uploading. Filtering anyway would hide it.
    let pred = UploadPrediction(
        categoryIds: ["resumes"],
        tags: ["Resumes"],
        confidence: 0.94,
        source: "rule",
        matchedFiles: [
            MatchedFile(path: "/Downloads/Old_Resume.pdf", name: "Old_Resume.pdf",
                        tags: ["Resumes"], modifiedTimestamp: 100, matchScore: 4)
        ],
        evidenceOrigin: .button
    )
    let fresh = MatchedFile(
        path: "/Downloads/Jane_Resume_Final.pdf", name: "Jane_Resume_Final.pdf",
        tags: [], modifiedTimestamp: Date().timeIntervalSince1970 - 60, matchScore: 0
    )
    let ctx = UploadContext(buttonLabel: "Upload Resume")
    #expect(pred.filterSuppressionReason(context: ctx, config: config, recentFiles: [fresh]) == .freshFileHidden)
    #expect(pred.openPanelFilterStrategy(context: ctx, config: config, recentFiles: [fresh]) == nil)
    // Without the fresh file the same prediction filters normally.
    #expect(pred.openPanelFilterStrategy(context: ctx, config: config) == .categoryTag("Resumes"))
}

@Test func freshInstallerOrUnrelatedMediaDoesNotBlock() {
    let config = KondoConfig()
    let pred = UploadPrediction(
        categoryIds: ["resumes"],
        tags: ["Resumes"],
        confidence: 0.94,
        source: "rule",
        matchedFiles: [
            MatchedFile(path: "/Downloads/Old_Resume.pdf", name: "Old_Resume.pdf",
                        tags: ["Resumes"], modifiedTimestamp: 100, matchScore: 4)
        ],
        evidenceOrigin: .button
    )
    let now = Date().timeIntervalSince1970
    let installer = MatchedFile(path: "/Downloads/Xcode_15.dmg", name: "Xcode_15.dmg",
                                tags: [], modifiedTimestamp: now - 30, matchScore: 0)
    let recording = MatchedFile(path: "/Downloads/Meeting_Recording.mp4", name: "Meeting_Recording.mp4",
                               tags: [], modifiedTimestamp: now - 30, matchScore: 0)
    let differentCategory = MatchedFile(path: "/Downloads/Boarding_Pass.pdf", name: "Boarding_Pass.pdf",
                                        tags: [], modifiedTimestamp: now - 30, matchScore: 0)
    let ctx = UploadContext(buttonLabel: "Upload Resume")
    #expect(pred.filterSuppressionReason(
        context: ctx, config: config, recentFiles: [installer, recording, differentCategory]
    ) == nil)
    #expect(pred.openPanelFilterStrategy(
        context: ctx, config: config, recentFiles: [installer, recording, differentCategory]
    ) == .categoryTag("Resumes"))
}

// MARK: - Fresh files are no longer invisible to retrieval

@Test func freshUntaggedResumeIsRetrievedAndKeepsTheFilterHonest() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("kondo-fresh-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    // Old tagged resume, plus a brand-new untagged one downloaded seconds ago.
    try Data(String(repeating: "senior product manager resume ", count: 8).utf8)
        .write(to: dir.appendingPathComponent("Old_Resume.pdf"))
    try FinderTags.applyTags(["Resumes"], to: dir.appendingPathComponent("Old_Resume.pdf"))
    try Data(String(repeating: "jane doe resume final ", count: 8).utf8)
        .write(to: dir.appendingPathComponent("Jane_Resume_Final.pdf"))

    let ctx = UploadContext(
        buttonLabel: "Attach a file",
        windowTitle: "Messaging | LinkedIn",
        appName: "Aside",
        pageURL: "https://www.linkedin.com/messaging/thread/2-abc/",
        conversationText: "Alex\nCould you send me your resume?"
    )
    let pred = await UploadPredictor.predict(
        context: ctx, watchDirectoryURL: dir, catalog: FileCatalog(root: dir)
    )
    let names = pred.matchedFiles.map(\.name)
    #expect(names.contains("Old_Resume.pdf"))
    // The untagged fresh file is retrieved through its filename, so the filter no longer
    // hides the most likely upload target.
    #expect(names.contains("Jane_Resume_Final.pdf"))
    #expect(pred.openPanelFilterStrategy(context: ctx, config: KondoConfig()) == nil)
    #expect(!pred.suggestions(context: ctx, recentUploadPaths: []).isEmpty)
}

@Test func recentlyConfirmedUploadRanksFirst() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("kondo-uploadmem-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    for name in ["Resume_A.pdf", "Resume_B.pdf"] {
        try Data(String(repeating: "product manager resume ", count: 8).utf8)
            .write(to: dir.appendingPathComponent(name))
        try FinderTags.applyTags(["Resumes"], to: dir.appendingPathComponent(name))
    }
    let boostedPath = dir.appendingPathComponent("Resume_B.pdf").path

    let pred = await UploadPredictor.predict(
        context: UploadContext(buttonLabel: "Upload Resume"),
        watchDirectoryURL: dir,
        catalog: FileCatalog(root: dir),
        recentUploadPaths: [boostedPath]
    )
    #expect(pred.matchedFiles.first?.name == "Resume_B.pdf")
}

// MARK: - Ledger upload memory

@Test func ledgerRecordsAndRanksUploadMemory() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("kondo-ledger-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let a = dir.appendingPathComponent("Resume_A.pdf")
    let b = dir.appendingPathComponent("Resume_B.pdf")
    try Data(String(repeating: "a", count: 128).utf8).write(to: a)
    try Data(String(repeating: "b", count: 128).utf8).write(to: b)
    let ledger = try Ledger(databaseURL: dir.appendingPathComponent("ledger.sqlite"))

    try await ledger.recordUpload(path: a.path, domain: "boards.greenhouse.io")
    try await ledger.recordUpload(path: b.path, domain: "boards.greenhouse.io")
    try await ledger.recordUpload(path: a.path, domain: "app.slack.com")

    let recent = try await ledger.recentUploadPaths(domain: "boards.greenhouse.io")
    #expect(recent == [b.path, a.path])
    #expect(try await ledger.recentUploadPaths(domain: "app.slack.com") == [a.path])
    #expect(try await ledger.recentUploadPaths(domain: "unknown.example.com").isEmpty)

    // Memory for a deleted file is pruned on the next record, so archived downloads
    // never rank first.
    try FileManager.default.removeItem(at: b)
    try await ledger.recordUpload(path: a.path, domain: "boards.greenhouse.io")
    #expect(try await ledger.recentUploadPaths(domain: "boards.greenhouse.io") == [a.path])
}

// MARK: - Exact duplicate groups

@Test func duplicateGroupsPickKeepersAndListIdenticalCopies() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("kondo-dups-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    let bytes = Data(String(repeating: "quarterly report ", count: 16).utf8)
    try bytes.write(to: dir.appendingPathComponent("Report_Q1.pdf"))
    try bytes.write(to: dir.appendingPathComponent("Report_Q1 copy.pdf"))
    try Data(String(repeating: "unrelated ", count: 16).utf8)
        .write(to: dir.appendingPathComponent("Other.pdf"))

    let catalog = FileCatalog(root: dir)
    let files = await catalog.snapshot()
    let groups = await LifecycleReview.exactDuplicateGroups(files: files)
    #expect(groups.count == 1)
    let group = try #require(groups.first)
    let names = [group.keeper.name] + group.duplicates.map(\.name)
    #expect(Set(names) == ["Report_Q1.pdf", "Report_Q1 copy.pdf"])
    #expect(group.duplicates.count == 1)
    #expect(await LifecycleReview.exactDuplicateCount(files: files) == 1)

    // The deterministic group is archivable through the same proposal flow the model path uses.
    let duplicate = try #require(group.duplicates.first)
    let proposal = try #require(LifecycleProposal(
        url: duplicate.url, reason: .duplicate, confidence: 1.0, usefulness: 0
    ))
    #expect(proposal.replacementURL == nil)
}

@Test func rankingAndHistoryCannotHideFreshFiles() {
    let old = MatchedFile(path: "/old", name: "Old.pdf", tags: ["Resumes"], modifiedTimestamp: 1, matchScore: 12)
    let new = MatchedFile(path: "/new", name: "Resume.pdf", tags: [], modifiedTimestamp: Date().timeIntervalSince1970, matchScore: 4)
    let pred = UploadPrediction(categoryIds: ["resumes"], tags: ["Resumes"], confidence: 1, source: "rule",
                                matchedFiles: [old, new], evidenceOrigin: .button)
    let ctx = UploadContext(buttonLabel: "Upload Resume")
    #expect(pred.openPanelFilterStrategy(context: ctx, config: KondoConfig(), recentFiles: [new]) == nil)
    let generic = UploadContext(buttonLabel: "Attach")
    #expect(pred.openPanelFilterStrategy(context: generic, config: KondoConfig()) == nil)
    #expect(pred.suggestions(context: generic, recentUploadPaths: [old.path]) == [old])
    #expect(pred.suggestions(context: generic, recentUploadPaths: []).isEmpty)
}

@Test func misleadingContextsNeverAuthorizeWrites() {
    let file = MatchedFile(path: "/resume", name: "Acme_Resume.pdf", tags: ["Resumes"], modifiedTimestamp: 1, matchScore: 9)
    let labels = ["", "Attach", "Choose File", "Upload", "Browse", "Select file", "Open", "Import", "Share",
                  "Upload documents", "Resume or invoice", "Upload resume and cover letter", "Don't upload resume",
                  "Upload resume or portfolio", "Resume upload help", "Careers", "Apply", "File", "Save", "Attach files"]
    for origin in [EvidenceOrigin.model, .button, .nearby, .window, .url, .extensions, .conversation] {
        let pred = UploadPrediction(categoryIds: ["resumes"], tags: ["Resumes"], confidence: 1,
                                    source: origin == .model ? "d1-2B" : "rule", matchedFiles: [file], evidenceOrigin: origin)
        for label in labels {
            let context = UploadContext(buttonLabel: label, windowTitle: "Acme Careers", nearbyText: "Upload Resume",
                                        pageURL: "https://jobs.ashbyhq.com/acme", allowedExtensions: ["pdf"])
            #expect(pred.openPanelFilterStrategy(context: context, config: KondoConfig()) == nil)
        }
    }
}
