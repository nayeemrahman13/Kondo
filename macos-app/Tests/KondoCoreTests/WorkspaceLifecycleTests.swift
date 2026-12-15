import CoreGraphics
import Foundation
import ImageIO
@testable import KondoCore
import Testing
import UniformTypeIdentifiers

private struct WorkspaceFixture {
    let root = FileCatalog.canonical(FileManager.default.temporaryDirectory)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }

    func file(_ path: String, text: String = "Temporary export. Safe to archive.",
              ageDays: Double = 60) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-ageDays * 86400)],
                                              ofItemAtPath: url.path)
        return url
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private struct LifecycleModel: DecisionEngine {
    var reason = "one_time"
    var confidence = 0.97
    var usefulness: Double? = 0.1
    var affirmative = true

    func decide(state: String, questions: [String: SystemOneQuestion], images: [String]) async throws -> SystemOneResponse {
        #expect(questions.count == 4)
        if case .score(_, let levels) = questions["usefulness"] {
            #expect((2...10).contains(levels.count))
        } else { Issue.record("Lifecycle review must ask a bounded usefulness score") }
        return SystemOneResponse(answers: [
            reason: .init(value: affirmative, noul: confidence),
            "usefulness": .init(score: usefulness.map { $0 * 4 }),
        ])
    }
}

@Test func workspacePreferencesMigrateWithoutResettingConfig() throws {
    var config = KondoConfig(watchDirectoryPath: "/tmp/custom", confidenceThreshold: 0.83, onboardingCompleted: true)
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
    json.removeValue(forKey: "workspace")
    let migrated = try JSONDecoder().decode(KondoConfig.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(migrated.watchDirectoryPath == "/tmp/custom")
    #expect(migrated.confidenceThreshold == 0.83)
    #expect(migrated.onboardingCompleted)
    #expect(migrated.workspaceSettings.includeDesktop)
    #expect(!migrated.workspaceSettings.lifecycleEnabled)
    config.workspaceSettings.workingFolderPaths = ["~/Desktop", "~/Desktop"]
    let roots = config.captureDirectoryURLs.map { $0.resolvingSymlinksInPath().path }
    #expect(Set(roots).count == roots.count)
    let restored = try JSONDecoder().decode(KondoConfig.self, from: JSONEncoder().encode(config))
    #expect(restored == config)
}

@Test func workspaceCatalogUnifiesRootsAndReconfigures() async throws {
    let fixture = try WorkspaceFixture()
    defer { fixture.remove() }
    let a = try fixture.file("Downloads/receipt.txt")
    let b = try fixture.file("Desktop/screenshot.txt")
    let c = try fixture.file("Work/Client/spec.txt")
    _ = try fixture.file("Work/Client/Nested/too-deep.txt")
    _ = try fixture.file("Work/.secret.txt")
    _ = try fixture.file("Work/.Kondo Archive/old.txt")
    try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("Work/link.txt"),
                                              withDestinationURL: a)
    let roots = ["Downloads", "Desktop", "Work"].map { fixture.root.appendingPathComponent($0, isDirectory: true) }
    let catalog = FileCatalog(root: roots[0], additionalRoots: [roots[1], roots[2], roots[2]])
    #expect(Set(await catalog.snapshot().map(\.url)) == Set([a, b, c]))
    let moved = c.deletingLastPathComponent().appendingPathComponent("spec-v2.txt")
    try FileManager.default.moveItem(at: c, to: moved)
    await catalog.update(paths: [c.path, moved.path], rescan: false)
    #expect(Set(await catalog.snapshot().map(\.url)) == Set([a, b, moved]))
    await catalog.configure(roots: [roots[1]], config: KondoConfig())
    #expect(await catalog.snapshot().map(\.url) == [b])
    await catalog.update(paths: [a.path], rescan: false)
    #expect(await catalog.snapshot().map(\.url) == [b])
}

private actor ReadyFiles {
    var urls = Set<URL>()
    func add(_ url: URL) { urls.insert(url) }
}

@Test func setupReplayOnlyDeliversFilesStillInWatchedFolders() async throws {
    let fixture = try WorkspaceFixture()
    defer { fixture.remove() }
    let download = try fixture.file("Downloads/new.txt")
    let removed = try fixture.file("Downloads/removed.txt")
    let temporary = try fixture.file("Downloads/new.part")
    let outside = try fixture.file("OldFolder/new.txt")
    try FileManager.default.removeItem(at: removed)
    _ = try fixture.file("Downloads/unrelated.txt")
    let ready = ReadyFiles()
    let watcher = DownloadsWatcher(watchDirectoryURL: download.deletingLastPathComponent(),
        stabilizeSeconds: 0.25, gracePeriodSeconds: 60) { await ready.add($0) }
    watcher.start()
    defer { watcher.stop() }
    watcher.recheck([download, removed, temporary, outside])
    for _ in 0..<40 {
        if await ready.urls.contains(download) { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(await ready.urls == [download])
}

@Test func workspaceWatcherDeliversMultipleRootsAndNestedCaptures() async throws {
    let fixture = try WorkspaceFixture()
    defer { fixture.remove() }
    let roots = ["Downloads", "Desktop", "Work"].map { fixture.root.appendingPathComponent($0, isDirectory: true) }
    for root in roots { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    let ready = ReadyFiles()
    let catalog = FileCatalog(root: roots[0], additionalRoots: Array(roots.dropFirst()))
    let watcher = DownloadsWatcher(watchDirectoryURL: roots[0], additionalDirectories: Array(roots.dropFirst()),
        stabilizeSeconds: 0.25, gracePeriodSeconds: 0, catalog: catalog) { await ready.add($0) }
    watcher.start()
    defer { watcher.stop() }
    let urls = try ["Downloads/airdrop.txt", "Desktop/screenshot.txt", "Work/Client/spec.txt"].map {
        try fixture.file($0)
    }
    _ = try fixture.file("Work/Client/Nested/ignored.txt")
    _ = try fixture.file("Desktop/.Kondo Archive/ignored.txt")
    for _ in 0..<80 {
        if await ready.urls.isSuperset(of: urls) { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(await ready.urls == Set(urls))
    #expect(Set(await catalog.snapshot().map(\.url)) == Set(urls))
}

@Test(arguments: [
    (0.97, Optional(0.1), true, true),
    (0.74, Optional(0.1), true, false),
    (0.99, Optional(0.8), true, false),
    (0.99, Optional(-0.2), true, false),
    (0.99, nil, true, false),
    (0.99, Optional(0.1), false, false),
])
func lifecycleRequiresCalibratedAgreement(_ confidence: Double, _ usefulness: Double?,
                                        _ affirmative: Bool, _ expected: Bool) async throws {
    let fixture = try WorkspaceFixture()
    defer { fixture.remove() }
    _ = try fixture.file("export.txt")
    let files = await FileCatalog(root: fixture.root).snapshot()
    let proposals = try await LifecycleReview.propose(files: files, config: KondoConfig(),
        engine: LifecycleModel(confidence: confidence, usefulness: usefulness, affirmative: affirmative))
    #expect((proposals.count == 1) == expected)
}

@Test func lifecycleRespectsAgeExpiryAndReplacementEvidence() async throws {
    let fixture = try WorkspaceFixture()
    defer { fixture.remove() }
    _ = try fixture.file("new.txt", ageDays: 2)
    let catalog = FileCatalog(root: fixture.root)
    #expect(try await LifecycleReview.propose(files: catalog.snapshot(), config: KondoConfig(),
                                             engine: LifecycleModel()).isEmpty)
    let old = try fixture.file("report-v1.txt")
    let new = try fixture.file("report-v2.txt", ageDays: 1)
    await catalog.rebuild()
    let superseded = try await LifecycleReview.propose(files: catalog.snapshot(), config: KondoConfig(),
                                                        engine: LifecycleModel(reason: "superseded"))
    #expect(superseded.map(\.url) == [old])
    #expect(superseded.first?.replacementURL == new)
    let now = try #require(ISO8601DateFormatter().date(from: "2026-12-13T12:00:00Z"))
    #expect(LifecycleReview.hasPastValidityDate("Coupon expires: 2026-11-30", now: now))
    #expect(!LifecycleReview.hasPastValidityDate("Coupon expires: 2026-12-12", now: now))
    #expect(!LifecycleReview.hasPastValidityDate("Coupon expires: 2027-01-01", now: now))
    #expect(!LifecycleReview.hasPastValidityDate("Receipt issued 2020-01-01", now: now))
    #expect(!LifecycleReview.hasPastValidityDate("expires: 2026-02-30", now: now))
    #expect(!LifecycleReview.hasPastValidityDate("expires: 2020-01-01; valid until: 2027-01-01", now: now))
    _ = try fixture.file("past.txt", text: "Boarding pass. Departure: 2020-01-01")
    _ = try fixture.file("future.txt", text: "Coupon expires: 2099-01-01")
    await catalog.rebuild()
    let expired = try await LifecycleReview.propose(files: catalog.snapshot(), config: KondoConfig(),
                                                   engine: LifecycleModel(reason: "expired"))
    #expect(expired.map { $0.url.lastPathComponent } == ["past.txt"])
}

@Test func lifecycleArchivesBatchesAndRestoresWithoutMetadataLoss() async throws {
    let fixture = try WorkspaceFixture()
    defer { fixture.remove() }
    let first = try fixture.file("export.txt")
    let second = try fixture.file("installer.dmg")
    try FinderTags.applyTags(["Keep tag"], to: first, colors: ["Keep tag": .blue])
    let raw = FinderTags.readRawEntries(at: first)
    let catalog = FileCatalog(root: fixture.root)
    let proposals = try await LifecycleReview.propose(files: catalog.snapshot(), config: KondoConfig(), engine: LifecycleModel())
    #expect(proposals.count == 2)
    let ledger = try Ledger(databaseURL: fixture.root.appendingPathComponent(".ledger/db.sqlite"))
    let batch = UUID()
    for proposal in proposals { _ = try await ledger.archive(proposal, batchID: batch) }
    #expect(!FileManager.default.fileExists(atPath: first.path))
    #expect(!FileManager.default.fileExists(atPath: second.path))
    let records = try await ledger.listOperations()
    #expect(records.count == 2)
    #expect(records.allSatisfy { $0.source == "lifecycle:\(batch.uuidString)" && $0.mode == "archive" })
    await catalog.rebuild()
    #expect(await catalog.snapshot().filter { $0.url.pathExtension != "sqlite" }.isEmpty)
    #expect(try await ledger.undoArchiveBatch(id: batch).count == 2)
    #expect(try String(contentsOf: first, encoding: .utf8) == "Temporary export. Safe to archive.")
    #expect(FinderTags.readRawEntries(at: first) == raw)
    #expect(try await ledger.isFileSeen(url: first))
    #expect(try await ledger.listOperations().allSatisfy { $0.status == "undone" })
    #expect(try await ledger.undoArchiveBatch(id: batch).isEmpty)
}

@Test func lifecycleRejectsChangedSourcesReplacementsAndUndoConflicts() async throws {
    let fixture = try WorkspaceFixture()
    defer { fixture.remove() }
    let old = try fixture.file("report-v1.txt")
    let new = try fixture.file("report-v2.txt", ageDays: 1)
    let catalog = FileCatalog(root: fixture.root)
    let proposal = try #require(try await LifecycleReview.propose(files: catalog.snapshot(), config: KondoConfig(),
        engine: LifecycleModel(reason: "superseded")).first)
    let ledger = try Ledger(databaseURL: fixture.root.appendingPathComponent(".ledger/db.sqlite"))
    try Data("Changed replacement".utf8).write(to: new)
    await #expect(throws: (any Error).self) { try await ledger.archive(proposal, batchID: UUID()) }
    await catalog.rebuild()
    let fresh = try #require(try await LifecycleReview.propose(files: catalog.snapshot(), config: KondoConfig(),
        engine: LifecycleModel()).first)
    let op = try await ledger.archive(fresh, batchID: UUID())
    try Data("New original".utf8).write(to: old)
    await #expect(throws: LedgerError.self) { try await ledger.undoOperation(id: op.id) }
    #expect(try String(contentsOf: old, encoding: .utf8) == "New original")
    try FileManager.default.removeItem(at: old)
    try Data("Edited archive".utf8).write(to: URL(fileURLWithPath: op.destPath))
    await #expect(throws: (any Error).self) { try await ledger.undoOperation(id: op.id) }
    #expect(try await ledger.listOperations().first?.status == "applied")
}

@Test func lifecycleReviewIsBoundedAndSupportsExclusions() async throws {
    let fixture = try WorkspaceFixture()
    defer { fixture.remove() }
    for n in 0..<25 { _ = try fixture.file("export-\(n).txt") }
    let files = await FileCatalog(root: fixture.root).snapshot()
    let proposals = try await LifecycleReview.propose(files: files, config: KondoConfig(), engine: LifecycleModel())
    #expect(proposals.count == LifecycleReview.batchLimit)
    let next = try await LifecycleReview.propose(files: files, config: KondoConfig(), engine: LifecycleModel(),
                                                excluding: Set(proposals.map { $0.url.path }))
    #expect(next.count == 5)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["KONDO_TEST_LIFECYCLE"] != nil))
func liveLifecycleDecisionsOnSyntheticFiles() async throws {
    let fixture = try WorkspaceFixture()
    defer { fixture.remove() }
    _ = try fixture.file("expired-boarding-pass.txt", text: "BOARDING PASS. Departure: 2020-01-01. Flight AB123. Valid only on the departure date. This pass cannot be used again.")
    _ = try fixture.file("future-coupon.txt", text: "Coupon. Valid until: 2099-12-31. Save 25% on your next purchase. Keep this coupon to redeem before the expiry date.")
    _ = try fixture.file("original-manuscript.txt", text: "Original unpublished manuscript. The only copy. Chapter one of my novel. Important creative work to preserve permanently.")
    let engine = LlamaServerEngine(port: Int.random(in: 39000...43999), idleTimeoutSeconds: 5)
    do {
        let proposals = try await LifecycleReview.propose(files: FileCatalog(root: fixture.root).snapshot(),
                                                         config: KondoConfig(), engine: engine)
        print("Live lifecycle synthetic suggestions: \(proposals.map { "\($0.url.lastPathComponent): \($0.reason), usefulness=\($0.usefulness), confidence=\($0.confidence)" })")
        #expect(proposals.map { $0.url.lastPathComponent } == ["expired-boarding-pass.txt"])
    } catch {
        await engine.shutdown()
        throw error
    }
    await engine.shutdown()
}

private func writeTinyPNG(at url: URL, ageHours: Double) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                              space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let image = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-ageHours * 3600)],
                                          ofItemAtPath: url.path)
}

private struct FlexibleLifecycleModel: DecisionEngine {
    let handler: @Sendable (String, [String: SystemOneQuestion], [String]) -> SystemOneResponse
    func decide(state: String, questions: [String: SystemOneQuestion], images: [String]) async throws -> SystemOneResponse {
        handler(state, questions, images)
    }
}

@Test func lifecycleEphemeralScreenshotRequires48HoursAndNonSensitive() async throws {
    let fixture = try WorkspaceFixture()
    defer { fixture.remove() }

    let oldShot = fixture.root.appendingPathComponent("Desktop/Screenshot 2026-12-01 at 10.00.00.png")
    let recentShot = fixture.root.appendingPathComponent("Desktop/Screenshot 2026-12-13 at 10.00.00.png")
    try writeTinyPNG(at: oldShot, ageHours: 72)
    try writeTinyPNG(at: recentShot, ageHours: 30)

    let catalog = FileCatalog(root: fixture.root.appendingPathComponent("Desktop", isDirectory: true))
    let engine = FlexibleLifecycleModel { _, questions, _ in
        #expect(questions["ephemeral_screenshot"] != nil)
        #expect(questions.count == 5)
        return SystemOneResponse(answers: [
            "ephemeral_screenshot": .init(value: true, noul: 0.95),
            "usefulness": .init(score: 0.5),
        ])
    }

    let proposals = try await LifecycleReview.propose(files: await catalog.snapshot(), config: KondoConfig(), engine: engine)
    #expect(proposals.map(\.url) == [oldShot])
    #expect(proposals.first?.reason == .ephemeralScreenshot)

    // High usefulness blocks suggestion
    let usefulEngine = FlexibleLifecycleModel { _, _, _ in
        SystemOneResponse(answers: [
            "ephemeral_screenshot": .init(value: true, noul: 0.96),
            "usefulness": .init(score: 3.0),
        ])
    }
    #expect(try await LifecycleReview.propose(files: await catalog.snapshot(), config: KondoConfig(), engine: usefulEngine).isEmpty)
}

@Test func lifecycleDetectsExactDuplicatesAndContentRevisionsAcrossFolders() async throws {
    let fixture = try WorkspaceFixture()
    defer { fixture.remove() }

    // 1. Exact byte duplicate across two different folders with completely different filenames
    let dupBody = "Quarterly architecture specification document with exact duplicate content across folders."
    let olderCopy = try fixture.file("Downloads/download (1).txt", text: dupBody, ageDays: 10)
    let newerOriginal = try fixture.file("Work/Architecture_Spec_Final.txt", text: dupBody, ageDays: 2)

    let roots = ["Downloads", "Work"].map { fixture.root.appendingPathComponent($0, isDirectory: true) }
    let catalog = FileCatalog(root: roots[0], additionalRoots: [roots[1]])

    let dupEngine = FlexibleLifecycleModel { state, _, _ in
        let hasMatch = state.contains("Match signal: identical file bytes")
        return SystemOneResponse(answers: [
            "superseded": .init(value: hasMatch, noul: hasMatch ? 0.96 : 0.05),
            "usefulness": .init(score: 0.4),
        ])
    }

    let dupProposals = try await LifecycleReview.propose(files: await catalog.snapshot(), config: KondoConfig(), engine: dupEngine)
    #expect(dupProposals.count == 1)
    #expect(dupProposals.first?.url == olderCopy)
    #expect(dupProposals.first?.reason == .duplicate)
    #expect(dupProposals.first?.replacementURL == newerOriginal)

    // Archiving validates the kept copy still exists and hasn't changed
    let ledger = try Ledger(databaseURL: fixture.root.appendingPathComponent(".ledger/dup.sqlite"))
    let op = try await ledger.archive(try #require(dupProposals.first), batchID: UUID())
    #expect(op.mode == "archive")
    #expect(FileManager.default.fileExists(atPath: newerOriginal.path))

    // 2. Renamed content revision (different filenames, overlapping content)
    let fixture2 = try WorkspaceFixture()
    defer { fixture2.remove() }
    let oldResume = try fixture2.file("Downloads/Resume_Old.txt",
        text: "Alex Rivera Staff Backend Engineer Swift Rust distributed systems storage platform telemetry metrics", ageDays: 20)
    let newResume = try fixture2.file("Work/CV_Backend_2026.txt",
        text: "Alex Rivera Staff Backend Engineer Swift Rust distributed systems storage platform telemetry metrics 2026 leadership", ageDays: 2)

    let roots2 = ["Downloads", "Work"].map { fixture2.root.appendingPathComponent($0, isDirectory: true) }
    let catalog2 = FileCatalog(root: roots2[0], additionalRoots: [roots2[1]])
    let revEngine = FlexibleLifecycleModel { state, _, _ in
        let matched = state.contains("Match signal: matching document content") && state.contains("2026 leadership")
        return SystemOneResponse(answers: [
            "superseded": .init(value: matched, noul: matched ? 0.94 : 0.05),
            "usefulness": .init(score: 0.4),
        ])
    }

    let revProposals = try await LifecycleReview.propose(files: await catalog2.snapshot(), config: KondoConfig(), engine: revEngine)
    #expect(revProposals.map(\.url) == [oldResume])
    #expect(revProposals.first?.reason == .superseded)
    #expect(revProposals.first?.replacementURL == newResume)
}

@Test func lifecycleValidityDateSupportsNamedMonthsAndRejectsAmbiguousNumeric() throws {
    let now = try #require(ISO8601DateFormatter().date(from: "2026-12-13T12:00:00Z"))
    #expect(LifecycleReview.hasPastValidityDate("Valid until: Oct 14, 2026", now: now))
    #expect(LifecycleReview.hasPastValidityDate("Departure: 14 October 2026", now: now))
    #expect(!LifecycleReview.hasPastValidityDate("Valid until: Dec 10, 2026", now: now))
    #expect(!LifecycleReview.hasPastValidityDate("Event date: Jan 15, 2027", now: now))
    #expect(!LifecycleReview.hasPastValidityDate("Expires: 03/04/2025", now: now))
}
