import Foundation
import KondoCore
import Testing

@Test func localSearchCombinesDatesNamesTagsTypesAndContent() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let invoice = root.appendingPathComponent("Stripe-Invoice.pdf")
    let photo = root.appendingPathComponent("Stripe.jpg")
    let resume = root.appendingPathComponent("Résumé.pdf")
    for file in [invoice, photo, resume] { try Data().write(to: file) }
    try FinderTags.applyTags(["Receipts"], to: invoice, colors: ["Receipts": .green])
    let now = Date()
    let past = try #require(Calendar.current.date(byAdding: .month, value: -1, to: now))
    try fm.setAttributes([.modificationDate: past], ofItemAtPath: invoice.path)
    let files = await FileCatalog(root: root).snapshot()
    #expect(FileSearch("that invoice from stripe last month", now: now).results(in: files).map(\.name) == [invoice.lastPathComponent])
    #expect(FileSearch("stripe images").results(in: files).map(\.name) == ["Stripe.jpg"])
    #expect(FileSearch("PDFs from receipts").results(in: files).map(\.name) == ["Stripe-Invoice.pdf"])
    #expect(FileSearch("resume").results(in: files).map(\.name) == ["Résumé.pdf"])
    #expect(FileSearch("today stripe").results(in: files).map(\.name) == ["Stripe.jpg"])
    #expect(FileSearch("unknown").results(in: files).isEmpty)
    let first = try #require(files.first?.id)
    #expect(FileSearch("balance").results(in: files, contentHits: [first, "/external"]).count == 1)
    #expect(FileSearch("").results(in: files, limit: 2).count == 2)
}

private struct RequestModel: DecisionEngine {
    func decide(state: String, questions: [String: SystemOneQuestion], images: [String]) async throws -> SystemOneResponse {
        SystemOneResponse(answers: [
            "category": .init(choice: "receipts", confidence: 0.99),
            "paid": .init(noul: state.contains("pending") ? 0.01 : 0.97),
            "is_sensitive": .init(noul: 0.01),
            "document_type": .init(choice: "receipt", confidence: 0.96)
        ])
    }
}

@Test func semanticSearchPreservesHardConstraintsAndUsesDocumentTerms() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let catalog = FileCatalog(root: root)
    let engine = RequestModel()
    for (name, text) in [("scan.txt", "Cedar paid"), ("x.txt", "Acme pending"), ("y.txt", "Furniture paid")] {
        try Data(text.utf8).write(to: root.appendingPathComponent(name))
    }
    for file in await catalog.snapshot() {
        try await catalog.indexFile(file, config: KondoConfig(), engine: engine)
    }
    let files = await catalog.snapshot()
    #expect(FileSearch("cedar").results(in: files).map(\.name) == ["scan.txt"])
    let query = "Cedar proof of payment"
    let intent = await DocumentIntent.interpret(query, config: KondoConfig(), engine: engine)
    #expect(FileSearch(query).results(in: files, intent: intent).map(\.name) == ["scan.txt","y.txt"])
    #expect(FileSearch(query + " yesterday").results(in: files, intent: intent).isEmpty)
    #expect(FileSearch(query + " PDFs").results(in: files, intent: intent).isEmpty)
}
