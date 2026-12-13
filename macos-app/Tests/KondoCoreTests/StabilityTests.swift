import Foundation
@testable import KondoCore
import Testing

private func fixtureDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

@Test func watcherCanBeReleasedDuringFileChurn() throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("draft.txt")
    for _ in 0..<40 {
        var watcher: DownloadsWatcher? = DownloadsWatcher(watchDirectoryURL: root) { _ in
            Issue.record("A stopped watcher delivered a pending file")
        }
        watcher?.start()
        try Data("draft".utf8).write(to: file)
        watcher?.stop()
        watcher?.start()
        try FileManager.default.removeItem(at: file)
        watcher = nil
    }
}

@Test func malformedLimitsAndRepeatedCategoriesAreSafe() throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"))
    var config = KondoConfig(maxTags: -1, gracePeriodSeconds: 1e100)
    let category = try #require(config.categories.first)
    config.categories.append(category)
    try store.save(config)
    let loaded = store.load()
    #expect(loaded.maxTags == KondoConfig().maxTags)
    #expect(loaded.gracePeriodSeconds == KondoConfig().gracePeriodSeconds)
    #expect(loaded.categoryCriteria[category.id] == category.description)
    #expect(loaded.labelCriteria["other"] == nil)
    let file = root.appendingPathComponent("draft.txt")
    try Data("draft".utf8).write(to: file)
    #expect(FileExtractor.extract(from: file, maxTextChars: Int.max).textPreview == "draft")
    #expect(!FileExtractor.extract(from: file, maxTextChars: -1).textPreview.contains("draft"))
}

@Test func largeDocumentFallsBackToArchiveListing() throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let word = root.appendingPathComponent("word")
    try FileManager.default.createDirectory(at: word, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("sample.docx")
    for size in [128, 5 * 1024 * 1024] {
        try Data(repeating: 65, count: size).write(to: word.appendingPathComponent("document.xml"))
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = root
        zip.arguments = ["-q", file.path, "word/document.xml"]
        try zip.run()
        zip.waitUntilExit()
        try #require(zip.terminationStatus == 0)
        let preview = FileExtractor.extract(from: file).textPreview
        if size == 128 {
            #expect(preview == String(repeating: "A", count: size))
        } else {
            #expect(preview.contains("word/document.xml"))
        }
    }
}

@Test func delayedRequestsCannotRestartHelperAfterQuit() async {
    let engine = LlamaServerEngine()
    await engine.shutdown()
    await engine.shutdown()
    await #expect(throws: CancellationError.self) {
        _ = try await engine.decide(state: "late request", questions: [:])
    }
    #expect(await !engine.isRunning)
}
