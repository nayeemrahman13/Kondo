import Foundation
@testable import KondoCore
import Testing

@Test func modelResidencyMatchesMemoryTier() {
    let gib: UInt64 = 1 << 30
    #expect(LlamaServerEngine.idleSeconds(physicalMemory: 8 * gib) == 30)
    #expect(LlamaServerEngine.idleSeconds(physicalMemory: 16 * gib) == 120)
    #expect(LlamaServerEngine.idleSeconds(physicalMemory: 24 * gib) == 300)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"] != nil))
func localInferenceLifecycle() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"])
    let engine = LlamaServerEngine(modelsDirectory: KondoPaths.modelsDirectory,
        port: Int.random(in: 49000...59000), idleTimeoutSeconds: 1,
        binary: URL(fileURLWithPath: binary))
    let questions: [String: SystemOneQuestion] = [
        "category": .choice(instructions: "Choose the single best primary category for this downloaded file.",
                            criteria: KondoConfig().categoryCriteria),
        "is_sensitive": .noul(instructions: "Does the document include sensitive personal information?")
    ]
    let receipt = "Paid in full. Receipt #30. Visa card payment of $45 for a train ticket."
    do {
        async let first = engine.decide(state: receipt, questions: questions)
        async let second = engine.decide(state: String(repeating: "Invoice line item, $30. ", count: 140),
                                         questions: questions)
        let (one, two) = try await (first, second)
        #expect(one.answers["category"]?.choice != nil)
        #expect(two.answers["is_sensitive"]?.noul != nil)
        #expect(await engine.isRunning)
        #expect(await !engine.visionLoaded)

        let icon = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/AppIcon.png")
        let image = try Data(contentsOf: icon).base64EncodedString()
        let visual = try await engine.decide(state: "App icon", questions: questions,
                                             images: ["data:image/png;base64," + image])
        #expect(visual.answers["category"]?.choice != nil)
        #expect(await engine.visionLoaded)
        let again = try await engine.decide(state: receipt, questions: questions)
        #expect(one.answers["category"]?.choice == again.answers["category"]?.choice)
        #expect(await engine.visionLoaded)
        await engine.handleMemoryPressure(true)
        #expect(await !engine.isRunning)
        await engine.handleMemoryPressure(false)
        _ = try await engine.decide(state: receipt, questions: questions)
        #expect(await !engine.visionLoaded)
        try await Task.sleep(for: .milliseconds(1400))
        #expect(await !engine.isRunning)
    } catch {
        await engine.shutdown()
        throw error
    }
    await engine.shutdown()
}
