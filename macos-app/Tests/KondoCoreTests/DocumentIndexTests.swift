import Foundation
@testable import KondoCore
import Testing

private actor IndexModel: DecisionEngine {
    var calls = 0
    func decide(state: String, questions: [String: SystemOneQuestion], images: [String]) async throws -> SystemOneResponse {
        #expect(state.contains("Cedar"))
        if questions["document_type"] != nil {
            calls += 1
            return SystemOneResponse(answers: [
                "category": .init(choice: "receipts", confidence: 0.95),
                "document_type": .init(choice: "receipt", confidence: 0.92),
                "paid": .init(noul: 0.98),
                "is_sensitive": .init(noul: state.contains("private") ? 0.99 : 0.02)
            ])
        }
        #expect(questions["needs_action"] != nil)
        return SystemOneResponse(answers: [
            "needs_action": .init(value: false, noul: 0.04),
            "obligation": .init(choice: "reimbursable", confidence: 0.92),
        ])
    }
}

@Test func persistentProfilesFollowEditsRenamesAndClears() async throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("Downloads")
    let cache = base.appendingPathComponent("cache")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let file = root.appendingPathComponent("scan.txt")
    try Data("Cedar stationery payment".utf8).write(to: file)
    let model = IndexModel()
    let config = KondoConfig()
    let catalog = FileCatalog(root: root, cacheDirectory: cache)
    let organizer = FileOrganizer(config: config, catalog: catalog)
    _ = try await organizer.plan(for: file, in: root, engine: model)
    let reopened = FileCatalog(root: root, cacheDirectory: cache)
    let profile = try #require(await reopened.snapshot().first?.profile)
    #expect(profile.type == .receipt)
    #expect(profile.overlap(DocumentProfile.tokens("cedar")) == 1)
    let data = try Data(contentsOf: #require(fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).first))
    #expect(data.range(of: Data("Cedar".utf8)) == nil)
    _ = try await FileOrganizer(config: config, catalog: reopened).plan(for: file, in: root, engine: model)
    #expect(await model.calls == 1)
    let renamed = root.appendingPathComponent("new.txt")
    try fm.moveItem(at: file, to: renamed)
    await reopened.update(paths: [file.path, renamed.path], rescan: false)
    #expect(await reopened.snapshot().first?.profile == profile)
    try Data("Cedar private material changed".utf8).write(to: renamed)
    await reopened.update(paths: [renamed.path], rescan: false)
    let edited = try #require(await reopened.snapshot().first)
    #expect(edited.profile == nil)
    try await reopened.indexFile(edited, config: config, engine: model)
    let result = try #require(await reopened.snapshot().first?.profile)
    #expect(result.sensitive)
    #expect(result.overlap(DocumentProfile.tokens("Cedar")) == 0)
    #expect(await model.calls == 2)
    await reopened.clearProfiles()
    #expect(await reopened.snapshot().first?.profile == nil)
    #expect(try fm.contentsOfDirectory(atPath: cache.path).isEmpty)
}

@Test func modelInterpretsPaymentIntent() async throws {
    let model = IndexModel()
    let intent = await DocumentIntent.interpret("Cedar proof of payment", config: KondoConfig(), engine: model)
    #expect(intent?.type == .receipt)
    #expect(intent?.wantsPayment == true)
    #expect(intent?.category == "receipts")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"] != nil))
func realDocumentAndIntent() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"])
    let engine = LlamaServerEngine(modelsDirectory: KondoPaths.modelsDirectory,
        port: Int.random(in: 40000...48000), idleTimeoutSeconds: 5,
        binary: URL(fileURLWithPath: binary))
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let file = root.appendingPathComponent("scan.txt")
    try Data("Receipt #651. Acme, 12 Jan. Web hosting $45. Paid via Visa ending 0101. Balance $0.".utf8).write(to: file)
    let catalog = FileCatalog(root: root)
    do {
        let item = try #require(await catalog.snapshot().first)
        try await catalog.indexFile(item, config: KondoConfig(), engine: engine)
        let profile = try #require(await catalog.snapshot().first?.profile)
        let intent = try #require(await DocumentIntent.interpret("proof of payment for an expense reimbursement",
                                                                config: KondoConfig(), engine: engine))
        #expect(profile.category == "receipts")
        #expect(intent.score(profile) > 0)
    } catch {
        await engine.shutdown()
        throw error
    }
    await engine.shutdown()
}
