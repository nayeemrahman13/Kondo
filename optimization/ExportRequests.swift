import Foundation
import KondoCore

// Exercise the production text extractor and capture exactly what the organizer asks D1.
private struct Recorder: DecisionEngine {
    func decide(state: String, questions: [String: SystemOneQuestion], images: [String]) async throws -> SystemOneResponse {
        precondition(images.isEmpty)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(SystemOneRequest(state: state, questions: questions))
        FileHandle.standardOutput.write(data + Data([10]))
        return SystemOneResponse(answers: ["category": .init(choice: "other", confidence: 1)])
    }
}

@main
struct ExportRequests {
    static func main() async throws {
        let texts = try JSONDecoder().decode([String].self, from: FileHandle.standardInput.readDataToEndOfFile())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("scan.txt")
        let organizer = FileOrganizer(config: KondoConfig())
        for text in texts {
            try Data(text.utf8).write(to: file)
            _ = try await organizer.plan(for: file, in: root, engine: Recorder())
        }
    }
}
