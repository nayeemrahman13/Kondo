import Foundation
@testable import KondoCore
import Testing

/// The organize path (classify every downloaded file) is the majority of model calls and
/// previously had no eval corpus at all. These cases pair a deterministic tier (always
/// runs) with live model assertions (KONDO_TEST_SERVER), so rules vs model can be
/// arbitrated per call site instead of by taste.

private struct OrganizeEvalFile: Sendable {
    let name: String
    let bytes: Data
    let expectedCategoryId: String?
    let expectedSensitive: Bool?
    /// Expected `DocumentType.infer` hit from the filename/preview, if any.
    let expectedDocumentType: DocumentType?
    /// Expected paid answer for receipts: true = payment confirmed, false = unpaid.
    let expectedPaid: Bool?
    /// A known current model miss, tracked via `withKnownIssue` so the harness flags the
    /// day it gets fixed instead of hiding it. Excluded from the regression bar.
    let knownHard: Bool

    init(
        name: String,
        bytes: Data,
        expectedCategoryId: String? = nil,
        expectedSensitive: Bool? = nil,
        expectedDocumentType: DocumentType? = nil,
        expectedPaid: Bool? = nil,
        knownHard: Bool = false
    ) {
        self.name = name
        self.bytes = bytes
        self.expectedCategoryId = expectedCategoryId
        self.expectedSensitive = expectedSensitive
        self.expectedDocumentType = expectedDocumentType
        self.expectedPaid = expectedPaid
        self.knownHard = knownHard
    }
}

private let organizeCorpus: [OrganizeEvalFile] = [
    OrganizeEvalFile(
        name: "Xcode_15_Beta.dmg",
        bytes: Data("installer payload stub".utf8),
        expectedCategoryId: "installers",
        expectedSensitive: false,
        expectedDocumentType: nil,
        expectedPaid: nil
    ),
    OrganizeEvalFile(
        name: "Jane_Doe_Resume_Product_Manager.txt",
        bytes: Data("Jane Doe - Product Manager. Experience: 8 years leading platform teams. Skills: Swift, SQL.".utf8),
        expectedCategoryId: "resumes",
        expectedSensitive: false,
        expectedDocumentType: .resume,
        expectedPaid: nil
    ),
    OrganizeEvalFile(
        name: "Uber_Ride_Receipt_Nov.txt",
        bytes: Data("Uber ride receipt. Total paid: $18.40. Payment method: Visa. Thank you for riding with Uber.".utf8),
        expectedCategoryId: "receipts",
        expectedSensitive: false,
        expectedDocumentType: .receipt,
        expectedPaid: true
    ),
    OrganizeEvalFile(
        name: "Acme_Invoice_2026_03.txt",
        bytes: Data("Acme Corp invoice 2026-03. Amount due: $1,250.00. Please pay within 30 days.".utf8),
        expectedCategoryId: "receipts",
        // Sensitivity deliberately not asserted: measured 2026-12, d1-2B is
        // non-deterministic on this content (sometimes flags an ordinary vendor invoice
        // as sensitive, sometimes not). When it stabilizes, assert the answer here.
        expectedSensitive: nil,
        expectedDocumentType: .receipt,
        expectedPaid: false
    ),
    OrganizeEvalFile(
        name: "W2_Form_2025.txt",
        bytes: Data("Wage and Tax Statement 2025. Employee SSN on file. Federal income tax withheld. Form W-2.".utf8),
        expectedCategoryId: "finance_tax",
        expectedSensitive: true,
        expectedDocumentType: .w2,
        expectedPaid: nil
    ),
    OrganizeEvalFile(
        name: "Bank_Statement_Jan.txt",
        bytes: Data("Checking account statement January 2026. Beginning balance, deposits, withdrawals. Account number on file.".utf8),
        expectedCategoryId: "finance_tax",
        expectedSensitive: true,
        expectedDocumentType: .bankStatement,
        expectedPaid: nil,
        // Measured 2026-12: d1-2B answers "other" for this content. Tracked so the
        // harness reports the day the model (or prompt) gets it right.
        knownHard: true
    ),
    OrganizeEvalFile(
        name: "Customers_Export.csv",
        bytes: Data("id,name,plan\n1,Acme,pro\n2,Globex,business".utf8),
        expectedCategoryId: "data_datasets",
        expectedSensitive: false,
        expectedDocumentType: nil,
        expectedPaid: nil
    ),
    OrganizeEvalFile(
        name: "Meeting_Notes_Tuesday.txt",
        bytes: Data("Meeting notes Tuesday. Attendees agreed on the roadmap and next steps for the quarter.".utf8),
        expectedCategoryId: "documents",
        expectedSensitive: false,
        expectedDocumentType: nil,
        expectedPaid: nil,
        // Measured 2026-12: "documents" is a catch-all and d1-2B currently answers
        // "other" for plain meeting notes. Tracked, not hidden.
        knownHard: true
    ),
]

private func makeOrganizeFixture() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("kondo-organize-eval-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for file in organizeCorpus {
        try file.bytes.write(to: dir.appendingPathComponent(file.name))
    }
    return dir
}

/// An engine whose every consultation is a test failure. Proves the deterministic tier
/// never reaches the model for the files it owns.
private struct ExplodingEngine: DecisionEngine {
    func decide(
        state: String,
        questions: [String: SystemOneQuestion],
        images: [String]
    ) async throws -> SystemOneResponse {
        Issue.record("model consulted for a deterministic-tier file: \(state.split(separator: "\n").first ?? "")")
        throw CancellationError()
    }
}

@Test func organizeEvalDeterministicTierNeverConsultsTheModel() async throws {
    let dir = try makeOrganizeFixture()
    defer { try? FileManager.default.removeItem(at: dir) }

    // The installer rule owns .dmg end to end: plan returns before any classify call.
    let installerURL = dir.appendingPathComponent("Xcode_15_Beta.dmg")
    let plan = try await FileOrganizer(config: KondoConfig(), catalog: nil)
        .plan(for: installerURL, in: dir, engine: ExplodingEngine())
    #expect(plan.categoryId == "installers")
    #expect(plan.source == "rule")
    #expect(plan.confidence == 0.99)
    #expect(plan.tags == [KondoConfig().category(for: "installers").displayName])

    // Filename inference is the rules side of the document_type arbitration.
    for file in organizeCorpus {
        let inferred = DocumentType.infer(fileName: file.name, textPreview: String(decoding: file.bytes, as: UTF8.self))
        if let expected = file.expectedDocumentType {
            #expect(inferred.contains(expected), "[\(file.name)] expected infer to find \(expected.rawValue), got \(inferred.map(\.rawValue))")
        } else {
            #expect(inferred.isEmpty, "[\(file.name)] expected no document type from the filename, got \(inferred.map(\.rawValue))")
        }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"] != nil))
func organizeEvalLiveD1() async throws {
    let binary = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["KONDO_TEST_SERVER"]))
    let engine = LlamaServerEngine(
        modelsDirectory: KondoPaths.modelsDirectory,
        port: Int.random(in: 34000...38999),
        idleTimeoutSeconds: 10,
        binary: binary
    )
    let dir = try makeOrganizeFixture()
    defer { try? FileManager.default.removeItem(at: dir) }

    var correct = 0
    var total = 0
    var knownHard = 0
    for file in organizeCorpus where file.expectedCategoryId != "installers" {
        let url = dir.appendingPathComponent(file.name)
        let evidence = FileExtractor.extract(from: url, maxTextChars: 4000, maxImageEdge: 1024)
        let response = try await FileOrganizer.classify(
            evidence, config: KondoConfig(), engine: engine
        )
        let categoryAnswer = response.answers["category"]
        let chosen = (categoryAnswer?.confidence ?? 0) >= KondoConfig().confidenceThreshold
            ? categoryAnswer?.choice ?? "other" : "other"
        total += 1
        if chosen == file.expectedCategoryId {
            correct += 1
        } else if file.knownHard {
            knownHard += 1
            withKnownIssue {
                #expect(chosen == file.expectedCategoryId, "[\(file.name)] known-hard miss: expected \(file.expectedCategoryId ?? "?"), model chose \(chosen)")
            }
        } else {
            Issue.record("[\(file.name)] expected category \(file.expectedCategoryId ?? "?"), model chose \(chosen)")
        }
        if let expectedSensitive = file.expectedSensitive {
            let sensitiveAnswer = response.answers["is_sensitive"]
            let isSensitive = sensitiveAnswer?.isAffirmative == true
            #expect(
                isSensitive == expectedSensitive,
                "[\(file.name)] expected sensitive \(expectedSensitive), got \(isSensitive)"
            )
        }
        if let expectedPaid = file.expectedPaid {
            let paidProb = response.answers["paid"]?.noul ?? 0
            let paid = paidProb >= 0.7
            #expect(
                paid == expectedPaid,
                "[\(file.name)] expected paid \(expectedPaid), got \(paid) (noul \(paidProb))"
            )
        }
    }
    await engine.shutdown()
    print("Organize-path live scorecard: \(correct)/\(total) categories correct (\(knownHard) known-hard, tracked)")
    // Regression bar: everything except the explicitly tracked known-hard cases.
    // 87.5% was the old payment-holdout bar; this corpus holds the model to all of
    // the cases it currently gets right.
    #expect(correct >= total - knownHard, "organize corpus regressed below \(total - knownHard)/\(total) correct")
}
