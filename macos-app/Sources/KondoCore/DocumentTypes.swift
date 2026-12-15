import Foundation

public enum DocumentType: String, Codable, CaseIterable, Hashable, Sendable {
    // Identity
    case passport
    case driversLicense = "drivers_license"
    case stateID = "state_id"
    case residentCard = "resident_card"
    case ssnCard = "ssn_card"
    case birthCertificate = "birth_certificate"

    // Address & Residency
    case utilityBill = "utility_bill"
    case bankStatement = "bank_statement"
    case leaseAgreement = "lease_agreement"
    case mortgageStatement = "mortgage_statement"
    case propertyTaxBill = "property_tax_bill"

    // Income & Tax
    case payStub = "pay_stub"
    case w2 = "w2"
    case tax1099 = "tax_1099"
    case taxReturn = "tax_return"
    case offerLetter = "offer_letter"

    // Career & Education
    case resume
    case coverLetter = "cover_letter"
    case portfolio
    case transcript
    case diploma

    // Insurance & Banking
    case insuranceCard = "insurance_card"
    case voidedCheck = "voided_check"
    case wireDetails = "wire_details"

    // Travel & Receipts
    case boardingPass = "boarding_pass"
    case itinerary
    case receipt

    public var displayName: String {
        switch self {
        case .passport: "Passport"
        case .driversLicense: "Driver's License"
        case .stateID: "State ID"
        case .residentCard: "Permanent Resident Card"
        case .ssnCard: "Social Security Card"
        case .birthCertificate: "Birth Certificate"
        case .utilityBill: "Utility Bill"
        case .bankStatement: "Bank Statement"
        case .leaseAgreement: "Lease Agreement"
        case .mortgageStatement: "Mortgage Statement"
        case .propertyTaxBill: "Property Tax Bill"
        case .payStub: "Pay Stub"
        case .w2: "W-2"
        case .tax1099: "1099"
        case .taxReturn: "Tax Return"
        case .offerLetter: "Offer Letter"
        case .resume: "Resume"
        case .coverLetter: "Cover Letter"
        case .portfolio: "Portfolio"
        case .transcript: "Transcript"
        case .diploma: "Diploma"
        case .insuranceCard: "Insurance Card"
        case .voidedCheck: "Voided Check"
        case .wireDetails: "Bank Details"
        case .boardingPass: "Boarding Pass"
        case .itinerary: "Travel Itinerary"
        case .receipt: "Receipt"
        }
    }

    /// Underscore-only token indexed by macOS Spotlight (`kMDItemKeywords`) without conflicting with `:` query prefixes.
    public var spotlightKeyword: String {
        "kondo_doc_\(rawValue)"
    }

    public var parentCategoryId: String {
        switch self {
        case .passport, .driversLicense, .stateID, .residentCard, .ssnCard, .birthCertificate,
             .bankStatement, .leaseAgreement, .mortgageStatement, .propertyTaxBill,
             .payStub, .w2, .tax1099, .taxReturn, .offerLetter,
             .insuranceCard, .voidedCheck, .wireDetails:
            "finance_tax"
        case .utilityBill, .receipt:
            "receipts"
        case .resume, .coverLetter, .portfolio:
            "resumes"
        case .transcript, .diploma:
            "documents"
        case .boardingPass, .itinerary:
            "calendar_travel"
        }
    }

    public var description: String {
        switch self {
        case .passport: "Passport photo page or passport scan"
        case .driversLicense: "Driver's license front or back scan"
        case .stateID: "Government-issued state ID card or national ID"
        case .residentCard: "Permanent resident card, green card, or EAD card"
        case .ssnCard: "Social Security card"
        case .birthCertificate: "Official birth certificate"
        case .utilityBill: "Electric, gas, water, internet, or phone utility bill"
        case .bankStatement: "Monthly bank or credit card statement"
        case .leaseAgreement: "Residential lease or rental agreement"
        case .mortgageStatement: "Home mortgage statement"
        case .propertyTaxBill: "Property tax bill or assessment"
        case .payStub: "Employee pay stub or payslip"
        case .w2: "IRS Form W-2 wage and tax statement"
        case .tax1099: "IRS Form 1099 tax statement"
        case .taxReturn: "Federal or state income tax return (Form 1040)"
        case .offerLetter: "Employment offer letter or verification of employment"
        case .resume: "Resume or curriculum vitae (CV)"
        case .coverLetter: "Job application cover letter"
        case .portfolio: "Design, engineering, or work portfolio"
        case .transcript: "Academic or university transcript"
        case .diploma: "Degree certificate or diploma"
        case .insuranceCard: "Health, dental, vision, or auto insurance card"
        case .voidedCheck: "Voided check or direct deposit form"
        case .wireDetails: "Bank routing, ACH, or wire transfer instructions"
        case .boardingPass: "Airline or train boarding pass"
        case .itinerary: "Flight, hotel, or travel itinerary"
        case .receipt: "Purchase receipt or invoice"
        }
    }

    var matchRegex: String {
        switch self {
        case .passport:
            #"\bpassport\b(?!\s*(?:-\s*)?(?:style\s+)?(?:(?:photo|photos|picture|pictures|image|images)(?!\s+page\b)|headshot|renewal|application))"#
        case .driversLicense:
            #"\bdriver'?s?[\s_-]*licen[sc]e\b"#
        case .stateID:
            #"\b(state[\s_-]*id|national[\s_-]*id|government[\s_-]*(issued[\s_-]*)?id|real[\s_-]*id)\b"#
        case .residentCard:
            #"\b(permanent[\s_-]*resident|green[\s_-]*card|ead[\s_-]*card|residence[\s_-]*permit)\b"#
        case .ssnCard:
            #"\b(social[\s_-]*security[\s_-]*card|ssn[\s_-]*card)\b"#
        case .birthCertificate:
            #"\bbirth[\s_-]*certificate\b"#
        case .utilityBill:
            #"\b(utility[\s_-]*bill|electric[\s_-]*bill|gas[\s_-]*bill|water[\s_-]*bill|internet[\s_-]*bill|pg&?e[\s_-]*bill|coned[\s_-]*bill)\b"#
        case .bankStatement:
            #"\b(bank[\s_-]*statement|checking[\s_-]*statement|savings[\s_-]*statement|account[\s_-]*statement)\b"#
        case .leaseAgreement:
            #"\b(lease[\s_-]*agreement|rental[\s_-]*agreement|tenancy[\s_-]*agreement|apartment[\s_-]*lease|residential[\s_-]*lease)\b"#
        case .mortgageStatement:
            #"\bmortgage[\s_-]*statement\b"#
        case .propertyTaxBill:
            #"\bproperty[\s_-]*tax\b"#
        case .payStub:
            #"\b(pay[\s_-]*stub|payslip|earnings[\s_-]*statement)\b"#
        case .w2:
            #"(?<![A-Za-z0-9])w[\s_-]?2(?![A-Za-z0-9])"#
        case .tax1099:
            #"(?<![A-Za-z0-9])1099(?:[\s_-]?(?:nec|misc|int|div|b|k|r))?(?![A-Za-z0-9])"#
        case .taxReturn:
            #"\b(tax[\s_-]*return|form[\s_-]*1040|1040[\s_-]*return)\b"#
        case .offerLetter:
            #"\b(offer[\s_-]*letter|employment[\s_-]*verification|verification[\s_-]*of[\s_-]*employment)\b"#
        case .resume:
            #"\b(resume|resumes|curriculum[\s_-]*vitae|cv)\b"#
        case .coverLetter:
            #"\bcover[\s_-]*letter\b"#
        case .portfolio:
            #"\bportfolio\b"#
        case .transcript:
            #"\btranscript\b"#
        case .diploma:
            #"\b(diploma|degree[\s_-]*certificate)\b"#
        case .insuranceCard:
            #"\b(insurance[\s_-]*card|health[\s_-]*insuran[cs]e|auto[\s_-]*insuran[cs]e|medical[\s_-]*insuran[cs]e)\b"#
        case .voidedCheck:
            #"\b(voided[\s_-]*check|direct[\s_-]*deposit[\s_-]*form)\b"#
        case .wireDetails:
            #"\b(wire[\s_-]*details|wire[\s_-]*instructions|routing[\s_-]*number)\b"#
        case .boardingPass:
            #"\bboarding[\s_-]*pass\b"#
        case .itinerary:
            #"\b(itinerary|flight[\s_-]*schedule|travel[\s_-]*confirmation)\b"#
        case .receipt:
            #"\b(receipt|invoice)\b"#
        }
    }

    /// Infers fine-grained document types from filename and optional extracted text preview.
    public static func infer(fileName: String, textPreview: String = "") -> [DocumentType] {
        let normalizedName = fileName.replacingOccurrences(of: "_", with: " ")
        let combined = textPreview.isEmpty ? normalizedName : "\(normalizedName)\n\(textPreview)"
        var matched: [DocumentType] = []
        for docType in DocumentType.allCases {
            if combined.range(of: docType.matchRegex, options: [.regularExpression, .caseInsensitive]) != nil {
                matched.append(docType)
            }
        }
        return matched
    }
}

public enum DocumentBundle: String, Codable, CaseIterable, Sendable {
    case proofOfIdentity = "proof_of_identity"
    case proofOfAddress = "proof_of_address"
    case proofOfIncome = "proof_of_income"
    case workAuthorization = "work_authorization"

    public var displayName: String {
        switch self {
        case .proofOfIdentity: "Proof of Identity"
        case .proofOfAddress: "Proof of Address"
        case .proofOfIncome: "Proof of Income"
        case .workAuthorization: "Work Authorization"
        }
    }

    public var documentTypes: [DocumentType] {
        switch self {
        case .proofOfIdentity:
            [.passport, .driversLicense, .stateID, .residentCard]
        case .proofOfAddress:
            [.utilityBill, .bankStatement, .leaseAgreement, .mortgageStatement, .propertyTaxBill]
        case .proofOfIncome:
            [.payStub, .w2, .tax1099, .taxReturn, .offerLetter]
        case .workAuthorization:
            [.passport, .residentCard, .ssnCard, .driversLicense]
        }
    }

    fileprivate var matchRegex: String {
        switch self {
        case .proofOfIdentity:
            #"\b(proof[\s_-]*of[\s_-]*identity|identity[\s_-]*verification|verify[\s_-]*your[\s_-]*identity|government[\s_-]*issued[\s_-]*photo[\s_-]*id|photo[\s_-]*id)\b"#
        case .proofOfAddress:
            #"\b(proof[\s_-]*of[\s_-]*address|proof[\s_-]*of[\s_-]*residency|address[\s_-]*verification|residency[\s_-]*verification)\b"#
        case .proofOfIncome:
            #"\b(proof[\s_-]*of[\s_-]*income|income[\s_-]*verification|verify[\s_-]*your[\s_-]*income)\b"#
        case .workAuthorization:
            #"\b(work[\s_-]*authorization|employment[\s_-]*eligibility|form[\s_-]*i[\s_-]?9|i-9[\s_-]*verification)\b"#
        }
    }
}

public struct DocumentRequirement: Equatable, Sendable {
    public let displayLabel: String
    public let documentTypes: [DocumentType]
    public let bundle: DocumentBundle?
    public let confidence: Double

    public init(
        displayLabel: String,
        documentTypes: [DocumentType],
        bundle: DocumentBundle? = nil,
        confidence: Double = 0.92
    ) {
        self.displayLabel = displayLabel
        self.documentTypes = documentTypes
        self.bundle = bundle
        self.confidence = confidence
    }
}

public enum DocumentRequirementParser {
    /// Parses page/section text around an upload button for acceptable document lists or known requirement bundles.
    public static func parse(from text: String) -> DocumentRequirement? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let matchedBundle = DocumentBundle.allCases.first { bundle in
            trimmed.range(of: bundle.matchRegex, options: [.regularExpression, .caseInsensitive]) != nil
        }

        // Extract explicitly listed fine-grained document types (excluding generic "resume"/"receipt" unless paired with a bundle or multi-doc list).
        var explicitTypes: [DocumentType] = []
        for docType in DocumentType.allCases {
            if trimmed.range(of: docType.matchRegex, options: [.regularExpression, .caseInsensitive]) != nil {
                explicitTypes.append(docType)
            }
        }

        // If a known bundle heading (e.g. "Proof of Identity") is present:
        if let bundle = matchedBundle {
            if !explicitTypes.isEmpty {
                return DocumentRequirement(
                    displayLabel: bundle.displayName,
                    documentTypes: explicitTypes,
                    bundle: bundle,
                    confidence: 0.95
                )
            }
            return DocumentRequirement(
                displayLabel: bundle.displayName,
                documentTypes: bundle.documentTypes,
                bundle: bundle,
                confidence: 0.90
            )
        }

        // Without a bundle heading, require either a specific non-generic doc type (like passport/w2/utility bill)
        // or 2+ explicit document types so coarse single-category buttons ("Upload Resume", "Attach Receipt")
        // continue using the standard category path cleanly.
        let genericCategoryBacked: Set<DocumentType> = [.resume, .receipt]
        let nonGenericMatches = explicitTypes.filter { !genericCategoryBacked.contains($0) }
        guard !nonGenericMatches.isEmpty || explicitTypes.count >= 2 else {
            return nil
        }

        let label: String
        switch explicitTypes.count {
        case 1:
            label = explicitTypes[0].displayName
        case 2:
            label = "\(explicitTypes[0].displayName) & \(explicitTypes[1].displayName)"
        default:
            label = "Matching Documents"
        }

        return DocumentRequirement(
            displayLabel: label,
            documentTypes: explicitTypes,
            bundle: nil,
            confidence: 0.92
        )
    }
}
