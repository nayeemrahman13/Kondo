import Foundation
@testable import KondoCore
import Testing

@Test func catalogTracksMetadataMovesAndRemovals() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let catalog = FileCatalog(root: root)
    let file = root.appendingPathComponent("Receipt.pdf")
    try Data().write(to: file)
    try Data().write(to: root.appendingPathComponent(".secret"))
    try Data().write(to: root.appendingPathComponent("Pending.crdownload"))
    try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: file)
    #expect(await catalog.snapshot().map(\.name) == ["Receipt.pdf"])
    try FinderTags.applyTags(["Travel"], to: file, colors: ["Travel": .green])
    await catalog.update(paths: [file.path], rescan: false)
    #expect(await catalog.snapshot().first?.tags == ["Travel"])
    let folder = root.appendingPathComponent("Travel", isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    let moved = folder.appendingPathComponent("Train.pdf")
    try fm.moveItem(at: file, to: moved)
    await catalog.update(paths: [file.path, moved.path], rescan: false)
    #expect(await catalog.snapshot().map(\.name) == ["Train.pdf"])
    try fm.removeItem(at: folder)
    await catalog.update(paths: [folder.path], rescan: false)
    #expect(await catalog.snapshot().isEmpty)
    try Data().write(to: file)
    await catalog.update(paths: [], rescan: true)
    #expect(await catalog.snapshot().count == 1)
}

@Test func retrievalFollowsCurrentFieldAndLiveCatalog() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let catalog = FileCatalog(root: root)
    let field = UploadContext(buttonLabel: "Upload Resume", windowTitle: "Acme",
        nearbyText: "Upload cover letter and portfolio\nAccepted file types: .PDF")
    func results() async -> [String] {
        await UploadPredictor.predict(context: field, watchDirectoryURL: root, catalog: catalog).matchedFiles.map(\.name)
    }
    #expect(await results().isEmpty)
    let urls = ["Acme_Resume.pdf", "Resume.pdf", "Acme_Resume.txt", "Cover_Letter.pdf"].map {
        root.appendingPathComponent($0)
    }
    for url in urls { try Data().write(to: url) }
    await catalog.update(paths: urls.map(\.path), rescan: false)
    #expect(await results() == ["Acme_Resume.pdf", "Resume.pdf"])
    try fm.removeItem(at: urls[0])
    #expect(await results() == ["Resume.pdf"])
}

@Test func watcherRefreshesCatalogWithoutOrganizingFiles() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let catalog = FileCatalog(root: root)
    let watcher = DownloadsWatcher(watchDirectoryURL: root, gracePeriodSeconds: 60, catalog: catalog) { _ in }
    watcher.start()
    defer { watcher.stop() }
    #expect(await catalog.snapshot().isEmpty)
    func waitForNames(_ names: [String]) async throws -> Bool {
        for _ in 0..<60 {
            if await catalog.snapshot().map(\.name) == names { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
    let file = root.appendingPathComponent("New.pdf")
    try Data("test".utf8).write(to: file)
    #expect(try await waitForNames(["New.pdf"]))
    let moved = root.appendingPathComponent("Moved.pdf")
    try fm.moveItem(at: file, to: moved)
    #expect(try await waitForNames(["Moved.pdf"]))
    try fm.removeItem(at: moved)
    #expect(try await waitForNames([]))
}

@Test func formatHintsAreRestrictedToExplicitLists() {
    #expect(UploadContext.requiredExtensions(in: "Accepted file types: .PDF, JPG or PNG") == ["jpeg", "jpg", "pdf", "png"])
    #expect(UploadContext.requiredExtensions(in: "Supported formats: SVG or EPS").isEmpty)
    #expect(UploadContext.requiredExtensions(in: "Download the PDF instructions").isEmpty)
}

private struct PaymentModel: DecisionEngine {
    func decide(state: String, questions: [String: SystemOneQuestion], images: [String]) async throws -> SystemOneResponse {
        SystemOneResponse(answers: [
            "category": .init(choice: "receipts", confidence: 0.94),
            "paid": .init(noul: state.contains("unpaid") ? 0.02 : 0.96),
            "is_sensitive": .init(noul: 0.01),
            "document_type": .init(choice: "receipt", confidence: 0.95)
        ])
    }
}

@Test func contextualPaymentRetrievalUsesEvidenceAndFormats() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    for (name, text) in [("a.txt","Cedar unpaid"), ("b.txt","Cedar settled"), ("c.md","Cedar settled"), ("d.txt","Acme settled")] {
        try Data(text.utf8).write(to: root.appendingPathComponent(name))
    }
    let catalog = FileCatalog(root: root)
    let engine = PaymentModel()
    for file in await catalog.snapshot() {
        try await catalog.indexFile(file, config: KondoConfig(), engine: engine)
    }
    let result = await UploadPredictor.predict(context: UploadContext(buttonLabel: "Cedar expense reimbursement",
        allowedExtensions: ["txt"]), watchDirectoryURL: root, engine: engine, useModel: true, catalog: catalog)
    #expect(result.source == "d1-2B")
    #expect(result.matchedFiles.map(\.name) == ["b.txt", "d.txt"])
    let generic = await UploadPredictor.predict(context: UploadContext(buttonLabel: "Choose file"),
        watchDirectoryURL: root, engine: engine, useModel: true, catalog: catalog)
    #expect(generic.matchedFiles.isEmpty)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"] != nil))
func livePaymentDialogUsesCachedEvidence() async throws {
    let engine = LlamaServerEngine(modelsDirectory: KondoPaths.modelsDirectory,
        port: Int.random(in: 34000...38999), idleTimeoutSeconds: 5,
        binary: URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"])))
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
        let prediction = await UploadPredictor.predict(
            context: UploadContext(buttonLabel: "proof of payment for an expense reimbursement"),
            watchDirectoryURL: root, engine: engine, useModel: true, catalog: catalog)
        #expect(prediction.source == "d1-2B")
        #expect(prediction.matchedFiles.map(\.name) == ["scan.txt"])
    } catch {
        await engine.shutdown()
        throw error
    }
    await engine.shutdown()
}
