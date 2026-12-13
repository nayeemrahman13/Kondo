import Foundation

/// A query is evaluated once against the taxonomy. Ranking is local and never sends file text again.
public struct DocumentIntent: Sendable, Equatable {
    public let category: String?
    public let type: DocumentType?
    public let wantsPayment: Bool
    public let confidence: Double

    public static func interpret(_ prompt: String, config: KondoConfig,
                                 engine: any DecisionEngine) async -> DocumentIntent? {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 3, !Task.isCancelled else { return nil }
        let questions: [String: SystemOneQuestion] = [
            "category": .choice(instructions: "Which type of file does the request ask for? Choose other for a vague request.",
                                criteria: config.categoryCriteria),
            "document_type": .choice(instructions: "Which specific document would fulfill the request? Choose other when unspecified.",
                                     criteria: DocumentProfile.typeCriteria),
            "paid": .noul(instructions: "Does the request specifically require proof of payment or reimbursement?")
        ]
        guard let response = try? await engine.decide(state: "File request:\n" + String(text.prefix(1500)),
                                                       questions: questions, images: []), !Task.isCancelled else { return nil }
        let category = response.answers["category"]
        let document = response.answers["document_type"]
        let threshold = max(0.75, config.confidenceThreshold)
        let type = (document?.confidence ?? 0) >= threshold ? document?.choice.flatMap(DocumentType.init(rawValue:)) : nil
        let id = type?.parentCategoryId ?? ((category?.confidence ?? 0) >= threshold ? category?.choice : nil)
        let paymentConfidence = response.answers["paid"]?.noul ?? 0
        let paid = paymentConfidence >= max(0.85, threshold)
        let valid = id.flatMap { $0 != "other" && config.categoryCriteria[$0] != nil ? $0 : nil }
        // A payment request has a dedicated decision independent of the broad category threshold.
        if paid, type == nil, valid == nil, category?.choice == "receipts", config.categoryCriteria["receipts"] != nil {
            return DocumentIntent(category: "receipts", type: nil, wantsPayment: true, confidence: paymentConfidence)
        }
        guard valid != nil || type != nil || paid else { return nil }
        return DocumentIntent(category: valid, type: type, wantsPayment: paid,
                              confidence: type != nil ? document?.confidence ?? 0 : category?.confidence ?? 0)
    }

    func score(_ profile: DocumentProfile) -> Int {
        if wantsPayment && (profile.paymentProbability ?? 0) < 0.7 { return 0 }
        if let type { return profile.type == type ? 6 : 0 }
        if let category { return profile.category == category ? 3 : 0 }
        return wantsPayment ? 2 : 0
    }
}
