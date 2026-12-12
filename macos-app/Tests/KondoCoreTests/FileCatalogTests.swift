import Foundation
import KondoCore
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
