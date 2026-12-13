import Foundation
@testable import KondoCore
import Testing

private struct ScreenshotEngine: DecisionEngine {
    var route = "post"
    var confidence = 0.95
    var safe = true
    var focusConfidence = 0.98
    var focus = "line1"
    var subject = "cat"

    func decide(state: String, questions: [String: SystemOneQuestion], images: [String]) async throws -> SystemOneResponse {
        #expect(images.count == 1)
        if questions["route"] != nil {
            return SystemOneResponse(answers: [
                "route": .init(choice: route, confidence: confidence),
                "private": .init(confidence: 0.99, value: !safe)
            ])
        }
        if questions["subject"] != nil {
            #expect(route == "visual")
            #expect(!state.contains("irrelevant caption"))
            return SystemOneResponse(answers: ["subject": .init(choice: subject, confidence: 0.99)])
        }
        #expect(questions["focus"] != nil)
        #expect((questions["source"] == nil) == (route == "conversation"))
        return SystemOneResponse(answers: [
            "source": .init(choice: "line0", confidence: 0.91),
            "focus": .init(choice: focus, confidence: focusConfidence)
        ])
    }
}

private func propose(_ text: String, _ engine: ScreenshotEngine) async throws -> String? {
    let evidence = ExtractedEvidence(fileURL: URL(fileURLWithPath: "/Screenshot 2026.png"),
        fileName: "Screenshot 2026.png", fileExtension: "png", fileSize: 50, mimeType: "image/png",
        textPreview: text, imageDataURL: "image")
    return try await ScreenshotNaming.propose(evidence, engine: engine, threshold: 0.75)
}

@Test func nameFromVisibleScreenshotFields() async throws {
    for (route, source, title) in [
        ("post", "Karpathy", "Tokenization"), ("website", "Linear", "Pricing"),
        ("product", "Apple", "MacBook Air"), ("error", "Xcode", "Build failed"),
        ("code", "Swift", "Spring animation"), ("receipt", "Cafe", "2026-12-12")
    ] {
        let name = try await propose("Follow\n\(source)\n\(title)", .init(route: route))
        #expect(name == "\(source) – \(title)")
    }
    let topic = try await propose("Person\nWeekend plans", .init(route: "conversation"))
    #expect(topic == "Weekend plans")
    let visual = try await propose("irrelevant caption", .init(route: "visual"))
    #expect(visual == "Cat")
    let meme = try await propose("", .init(route: "visual", subject: "buttons"))
    #expect(meme == "Two buttons meme")
}

@Test func screenshotAbstention() async throws {
    for engine in [ScreenshotEngine(route: "keep"), .init(route: "unknown"), .init(confidence: 0.4),
                   .init(safe: false), .init(focusConfidence: 0.55), .init(focus: "none"), .init(focus: "../secret"),
                   .init(route: "visual", subject: "other")] {
        let name = try await propose("Author\nTopic", engine)
        #expect(name == nil)
    }
    #expect(ScreenshotNaming.candidates("Get started\n../bad\npassword@host\n12345678\n.bad").isEmpty)
}
