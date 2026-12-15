import Foundation

public enum ActionObligation: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case needsAction = "needs_action"
    case reimbursable = "reimbursable"
    case taxRelevant = "tax_relevant"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .needsAction: "Needs Action"
        case .reimbursable: "Ready to Expense"
        case .taxRelevant: "Tax Relevant"
        }
    }

    public var tagColor: TagColor {
        switch self {
        case .needsAction: .orange
        case .reimbursable: .green
        case .taxRelevant: .purple
        }
    }

    public var symbol: String {
        switch self {
        case .needsAction: "exclamationmark.circle"
        case .reimbursable: "dollarsign.circle"
        case .taxRelevant: "building.columns"
        }
    }

    public var subtitle: String {
        switch self {
        case .needsAction: "Unpaid bills, unsigned contracts, forms requiring signature, or documents with an open deadline."
        case .reimbursable: "Completed receipts or paid invoices for travel, meals, lodging, or business expenses."
        case .taxRelevant: "Tax forms (W-2, 1099, 1040), deductible donation receipts, or tax statements."
        }
    }

    public static let workflowCriteria: [String: String] = [
        "reimbursable": "Completed receipt or paid invoice for travel, meals, lodging, transit, or business supplies suitable for expense reimbursement",
        "tax_relevant": "Tax form (W-2, 1099, 1040), deductible charity receipt, or tax statement to keep for tax filing",
        "none": "No expense or tax workflow applies, or uncertain",
    ]

    public static let queryCriteria: [String: String] = [
        "needs_action": "Files needing action, payment, signature, or response before a deadline",
        "reimbursable": "Receipts or paid invoices ready for expense reimbursement",
        "tax_relevant": "Tax forms, deductible receipts, or documents needed for tax filing",
        "none": "No specific action or obligation filter requested",
    ]

    private static let threshold = 0.80
    static let nonActionCategories: Set<String> = [
        "installers", "archives", "photos", "media_recordings",
    ]
    private static let taxDocumentTypes: Set<DocumentType> = [
        .w2, .tax1099, .taxReturn, .propertyTaxBill,
    ]

    public static func detect(
        from response: SystemOneResponse,
        category: String,
        documentType: DocumentType?
    ) -> [ActionObligation] {
        var found = Set<ActionObligation>()

        let paidAnswer = response.answers["paid"]
        let paidProb = paidAnswer?.noul ?? 0.0

        if let actionAnswer = response.answers["needs_action"],
           actionAnswer.isAffirmative,
           actionAnswer.effectiveConfidence >= threshold,
           !nonActionCategories.contains(category),
           !(category == "receipts" && paidProb >= 0.85) {
            found.insert(.needsAction)
        }

        if let workflow = response.answers["obligation"],
           let choice = workflow.choice,
           (workflow.confidence ?? 0.0) >= threshold {
            if choice == "reimbursable", (paidAnswer == nil || paidProb >= 0.50) {
                found.insert(.reimbursable)
            } else if choice == "tax_relevant" {
                found.insert(.taxRelevant)
            }
        }

        if let documentType, taxDocumentTypes.contains(documentType) {
            found.insert(.taxRelevant)
        }

        return allCases.filter { found.contains($0) }
    }

    public static func inferFromQuery(_ normalizedQuery: String) -> ActionObligation? {
        let padded = " " + normalizedQuery
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ") + " "
        guard padded.count > 2 else { return nil }

        let groups: [(ActionObligation, [String])] = [
            (.needsAction, ["needs action", "action needed", "action required", "unsigned", "unpaid", "to sign", "follow up", "followup"]),
            (.reimbursable, ["ready to expense", "reimbursable", "reimbursement", "reimburse", "expense report", "expenses", "expense"]),
            (.taxRelevant, ["tax relevant", "tax filing", "deductible", "deduction", "taxes", "tax"]),
        ]
        for (obligation, phrases) in groups {
            if phrases.contains(where: { padded.contains(" \($0) ") }) {
                return obligation
            }
        }
        return nil
    }
}
