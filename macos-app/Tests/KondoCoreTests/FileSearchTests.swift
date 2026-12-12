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
