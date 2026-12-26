import Foundation
@testable import KondoCore
import Testing

private func embeddingUnit(_ index: Int) -> [Float] {
    var vector = [Float](repeating: 0, count: SemanticSearch.embeddingDimensions)
    vector[index] = 1
    return vector
}

private actor EmbeddingStub: SemanticEmbeddingEngine {
    nonisolated var isModelReady: Bool { true }
    private(set) var documentInputs: [String] = []

    func embedQuery(_ query: String) async throws -> [Float] {
        embeddingUnit(0)
    }

    func embedDocument(fileName: String, text: String) async throws -> [Float] {
        documentInputs.append(SemanticSearch.documentInput(fileName: fileName, text: text))
        return text.contains("private") ? embeddingUnit(1) : embeddingUnit(0)
    }
}

private struct SemanticIndexModel: DecisionEngine {
    func decide(state: String, questions: [String: SystemOneQuestion], images: [String]) async throws -> SystemOneResponse {
        if questions["document_type"] != nil {
            return SystemOneResponse(answers: [
                "category": .init(choice: "receipts", confidence: 0.95),
                "document_type": .init(choice: "receipt", confidence: 0.92),
                "paid": .init(noul: 0.98),
                "is_sensitive": .init(noul: state.contains("private") ? 0.99 : 0.02),
            ])
        }
        return SystemOneResponse(answers: [
            "needs_action": .init(value: false, noul: 0.04),
            "obligation": .init(choice: "reimbursable", confidence: 0.92),
        ])
    }
}

@Test func embeddingPromptsAndCosineFollowEmbeddingGemma() {
    #expect(SemanticSearch.queryInput("apartment stuff") == "task: search result | query: apartment stuff")
    #expect(SemanticSearch.documentInput(fileName: "lease-scan.pdf", text: "Residential lease") ==
        "title: lease scan | text: Residential lease")
    #expect(SemanticSearch.documentInput(fileName: "zoom-design-review.mp4", text: "") ==
        "title: zoom design review | text: zoom design review")
    #expect(SemanticSearch.cosineSimilarity(embeddingUnit(0), embeddingUnit(0)) == 1)
    #expect(SemanticSearch.cosineSimilarity(embeddingUnit(0), embeddingUnit(1)) == 0)
}

@Test func semanticIndexPersistsOnlyNonSensitiveEmbeddings() async throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("Downloads")
    let cache = base.appendingPathComponent("cache")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    try Data("Cedar public receipt".utf8).write(to: root.appendingPathComponent("public.txt"))
    try Data("Cedar private receipt".utf8).write(to: root.appendingPathComponent("private.txt"))

    let embedder = EmbeddingStub()
    let engine = SemanticIndexModel()
    let config = KondoConfig()
    let catalog = FileCatalog(root: root, cacheDirectory: cache, semanticEmbedder: embedder)
    for file in await catalog.snapshot() {
        try await catalog.indexFile(file, config: config, engine: engine)
    }
    let profiles = await catalog.snapshot()
    let publicProfile = try #require(profiles.first { $0.name == "public.txt" }?.profile)
    let privateProfile = try #require(profiles.first { $0.name == "private.txt" }?.profile)
    #expect(publicProfile.semanticEmbedding == embeddingUnit(0))
    #expect(privateProfile.semanticEmbedding == nil)
    #expect(await embedder.documentInputs.count == 1)

    let reopened = FileCatalog(root: root, cacheDirectory: cache, semanticEmbedder: embedder)
    let restored = await reopened.snapshot()
    #expect(restored.first { $0.name == "public.txt" }?.profile?.semanticEmbedding == embeddingUnit(0))
    #expect(restored.first { $0.name == "private.txt" }?.profile?.semanticEmbedding == nil)
}

@Test func semanticBackfillRestoresAndUpdatesSavedProfiles() async throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("Downloads")
    let cache = base.appendingPathComponent("cache")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    try Data("Cedar public receipt".utf8).write(to: root.appendingPathComponent("public.txt"))

    let engine = SemanticIndexModel()
    let config = KondoConfig()
    let firstCatalog = FileCatalog(root: root, cacheDirectory: cache)
    for file in await firstCatalog.snapshot() {
        try await firstCatalog.indexFile(file, config: config, engine: engine)
    }
    let firstProfile = try #require(await firstCatalog.snapshot().first?.profile)
    #expect(firstProfile.semanticEmbedding == nil)

    try fm.moveItem(
        at: root.appendingPathComponent("public.txt"),
        to: root.appendingPathComponent("renamed-public.txt")
    )

    let embedder = EmbeddingStub()
    let reopened = FileCatalog(root: root, cacheDirectory: cache, semanticEmbedder: embedder)
    #expect(await reopened.indexMissingSemanticEmbeddings(config: config) == 1)
    let backfilledProfile = try #require(await reopened.snapshot().first?.profile)
    #expect(backfilledProfile.semanticEmbedding == embeddingUnit(0))
    #expect(await embedder.documentInputs.count == 1)
}

@Test func semanticBackfillEmbedsRenamedMediaByFilename() async throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("Downloads")
    let cache = base.appendingPathComponent("cache")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    try Data("audio".utf8).write(to: root.appendingPathComponent("voice-memo.mp3"))

    let engine = SemanticIndexModel()
    let config = KondoConfig()
    let firstCatalog = FileCatalog(root: root, cacheDirectory: cache)
    for file in await firstCatalog.snapshot() {
        try await firstCatalog.indexFile(file, config: config, engine: engine)
    }
    try fm.moveItem(
        at: root.appendingPathComponent("voice-memo.mp3"),
        to: root.appendingPathComponent("renamed-voice-memo.mp3")
    )

    let embedder = EmbeddingStub()
    let reopened = FileCatalog(root: root, cacheDirectory: cache, semanticEmbedder: embedder)
    #expect(await reopened.indexMissingSemanticEmbeddings(config: config) == 1)
    #expect(await reopened.snapshot().first?.profile?.semanticEmbedding == embeddingUnit(0))
    #expect(await embedder.documentInputs.count == 1)
}

@Test func semanticBackfillRefreshesFilenameOnlyVectorWhenExtensionReturns() async throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("Downloads")
    let cache = base.appendingPathComponent("cache")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    try Data("Cedar public receipt".utf8).write(to: root.appendingPathComponent("public.txt"))

    let engine = SemanticIndexModel()
    let config = KondoConfig()
    let firstCatalog = FileCatalog(root: root, cacheDirectory: cache)
    for file in await firstCatalog.snapshot() {
        try await firstCatalog.indexFile(file, config: config, engine: engine)
    }
    try fm.moveItem(
        at: root.appendingPathComponent("public.txt"),
        to: root.appendingPathComponent("public")
    )

    let embedder = EmbeddingStub()
    let extensionless = FileCatalog(root: root, cacheDirectory: cache, semanticEmbedder: embedder)
    #expect(await extensionless.indexMissingSemanticEmbeddings(config: config) == 1)
    var inputs = await embedder.documentInputs
    #expect(inputs.count == 1)
    #expect(inputs[0].contains("Cedar public receipt") == false)

    try fm.moveItem(
        at: root.appendingPathComponent("public"),
        to: root.appendingPathComponent("public.txt")
    )
    let restored = FileCatalog(root: root, cacheDirectory: cache, semanticEmbedder: embedder)
    #expect(await restored.indexMissingSemanticEmbeddings(config: config) == 1)
    inputs = await embedder.documentInputs
    #expect(inputs.count == 2)
    #expect(inputs[1].contains("Cedar public receipt"))
}

@Test func semanticBackfillRetriesWhenReadAccessReturns() async throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("Downloads")
    let cache = base.appendingPathComponent("cache")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let fileURL = root.appendingPathComponent("public.txt")
    try Data("Cedar public receipt".utf8).write(to: fileURL)

    let engine = SemanticIndexModel()
    let config = KondoConfig()
    let firstCatalog = FileCatalog(root: root, cacheDirectory: cache)
    for file in await firstCatalog.snapshot() {
        try await firstCatalog.indexFile(file, config: config, engine: engine)
    }

    let embedder = EmbeddingStub()
    let reopened = FileCatalog(root: root, cacheDirectory: cache, semanticEmbedder: embedder)
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)
    #expect(await reopened.indexMissingSemanticEmbeddings(config: config) == 0)
    #expect(await reopened.snapshot().first?.profile?.semanticEmbedding == nil)
    #expect(await embedder.documentInputs.isEmpty)

    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    #expect(await reopened.indexMissingSemanticEmbeddings(config: config) == 1)
    #expect(await reopened.snapshot().first?.profile?.semanticEmbedding == embeddingUnit(0))
    #expect(await embedder.documentInputs.count == 1)
}

@Test func semanticRecallIsAdditiveAndKeepsHardConstraints() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let exact = root.appendingPathComponent("apartment stuff.txt")
    let lease = root.appendingPathComponent("lease-scan.pdf")
    try Data().write(to: exact)
    try Data().write(to: lease)
    let files = await FileCatalog(root: root).snapshot()
    let leaseID = try #require(files.first { $0.name == "lease-scan.pdf" }?.id)
    let scores = [leaseID: 0.9]

    let additive = FileSearch("apartment stuff").results(in: files, semanticScores: scores)
    #expect(additive.map(\.name) == ["apartment stuff.txt", "lease-scan.pdf"])

    let pdfOnly = FileSearch("apartment stuff pdf").results(in: files, semanticScores: scores)
    #expect(pdfOnly.map(\.name) == ["lease-scan.pdf"])

    let missed = FileSearch("apartment stuff").results(in: files.filter { $0.id == leaseID }, semanticScores: scores)
    #expect(missed.map(\.name) == ["lease-scan.pdf"])
    #expect(FileSearch("unknown").results(in: files).isEmpty)
}
