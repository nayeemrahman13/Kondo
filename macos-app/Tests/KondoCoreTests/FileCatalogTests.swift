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
