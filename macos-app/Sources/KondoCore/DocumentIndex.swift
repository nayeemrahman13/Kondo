import CryptoKit
import Foundation

// Stable across same-volume moves and Finder tag changes, invalidated by a new file or edit.
struct DocumentRevision: Hashable, Sendable {
    let key: String

    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let identity = "\(info.st_dev)|\(info.st_ino)|\(info.st_birthtimespec.tv_sec)|\(info.st_birthtimespec.tv_nsec)"
        let revision = "\(info.st_size)|\(info.st_mtimespec.tv_sec)|\(info.st_mtimespec.tv_nsec)"
        key = SHA256.hash(data: Data("\(identity)|\(revision)".utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct DocumentProfile: Codable, Sendable, Equatable {
    public let category: String
    public let confidence: Double
    public let type: DocumentType?
    public let sensitive: Bool
    public let paymentProbability: Double?
    public let actions: [ActionObligation]
    let response: SystemOneResponse
    let contentHash: Data
    private let terms: Set<UInt64>
    public private(set) var semanticEmbedding: [Float]?
    public private(set) var semanticEmbeddingFileNameDigest: UInt64?

    // No raw OCR, thumbnails, filenames, extracted identifiers or query history.
    // Meaning vectors are still derived content, so sensitive and dev-config files
    // follow the existing term-index rule and never persist one.
    init(response: SystemOneResponse, text: String, config: KondoConfig, contentHash: Data) {
        self.response = response
        self.contentHash = contentHash
        let answer = response.answers["category"]
        confidence = answer?.confidence ?? 0
        category = confidence >= config.confidenceThreshold ? answer?.choice ?? "other" : "other"
        let document = response.answers["document_type"]
        let inferred = DocumentType.infer(fileName: "", textPreview: text)
        if (document?.confidence ?? 0) >= 0.75, let predicted = document?.choice.flatMap(DocumentType.init(rawValue:)) {
            type = predicted
        } else if inferred.count == 1, inferred.first?.parentCategoryId == category {
            type = inferred.first
        } else {
            type = nil
        }
        sensitive = response.answers["is_sensitive"]?.isAffirmative == true
        paymentProbability = response.answers["paid"]?.noul
        actions = ActionObligation.detect(from: response, category: category, documentType: type)
        let words = Self.words(text)
        terms = sensitive || category == "dev_config" ? [] : Set(words.prefix(256).map(Self.digest))
        semanticEmbedding = nil
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        category = try container.decode(String.self, forKey: .category)
        confidence = try container.decode(Double.self, forKey: .confidence)
        type = try container.decodeIfPresent(DocumentType.self, forKey: .type)
        sensitive = try container.decode(Bool.self, forKey: .sensitive)
        paymentProbability = try container.decodeIfPresent(Double.self, forKey: .paymentProbability)
        actions = try container.decodeIfPresent([ActionObligation].self, forKey: .actions) ?? []
        response = try container.decode(SystemOneResponse.self, forKey: .response)
        contentHash = try container.decode(Data.self, forKey: .contentHash)
        terms = try container.decode(Set<UInt64>.self, forKey: .terms)
        semanticEmbedding = try container.decodeIfPresent([Float].self, forKey: .semanticEmbedding)
        semanticEmbeddingFileNameDigest = try container.decodeIfPresent(UInt64.self, forKey: .semanticEmbeddingFileNameDigest)
    }

    var allowsSemanticEmbedding: Bool {
        !sensitive && category != "dev_config"
    }

    mutating func storeSemanticEmbedding(_ embedding: [Float], fileName: String) {
        guard allowsSemanticEmbedding, embedding.count == SemanticSearch.embeddingDimensions else { return }
        semanticEmbedding = embedding
        semanticEmbeddingFileNameDigest = Self.fileNameDigest(fileName)
    }

    static func fileNameDigest(_ fileName: String) -> UInt64 { digest(fileName) }

    private static func words(_ text: String) -> [String] {
        let normalized = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
        return normalized.split { !$0.isLetter && !$0.isNumber }.map { String($0) }
            .filter { (3...36).contains($0.count) && $0.allSatisfy(\.isLetter) }
    }

    private static func digest(_ term: String) -> UInt64 {
        SHA256.hash(data: Data(term.utf8)).prefix(8).reduce(0) { ($0 << 8) | UInt64($1) }
    }

    static func tokens(_ text: String) -> Set<UInt64> { Set(words(text).map(digest)) }
    func overlap(_ query: Set<UInt64>) -> Int { query.intersection(terms).count }

    public func jaccardOverlap(with other: DocumentProfile) -> Double {
        guard !terms.isEmpty, !other.terms.isEmpty else { return 0 }
        let shared = terms.intersection(other.terms).count
        guard shared > 0 else { return 0 }
        let union = terms.union(other.terms).count
        return union > 0 ? Double(shared) / Double(union) : 0
    }

    static let typeCriteria = Dictionary(uniqueKeysWithValues: DocumentType.allCases.map {
        ($0.rawValue, $0.description)
    }).merging(["other": "None of these document types or not enough evidence."]) { a, _ in a }
}

// Access is serialized by FileCatalog. Disk keys include the model, schema and classification settings.
struct DocumentIndex {
    let directory: URL?
    var profiles: [DocumentRevision: DocumentProfile] = [:]
    private let namespace: String

    init(directory: URL?, config: KondoConfig) {
        self.directory = directory
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let criteria = (try? encoder.encode(config.categoryCriteria)) ?? Data()
        // The vector field is additive and optional, so existing v5 profiles remain valid
        // and are backfilled instead of paying for d1 reclassification after upgrade.
        let schema = "v5-sensitive-clean|\(ModelSpec.modelFile.fileName)|\(config.maxTextChars)|\(config.maxImageEdge)|\(config.confidenceThreshold)"
        namespace = SHA256.hash(data: Data(schema.utf8) + criteria).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    func location(_ revision: DocumentRevision) -> URL? {
        directory?.appendingPathComponent("\(namespace)-\(revision.key).plist")
    }

    mutating func restore(_ revision: DocumentRevision) {
        guard profiles[revision] == nil, let file = location(revision),
              let data = try? Data(contentsOf: file) else { return }
        profiles[revision] = try? PropertyListDecoder().decode(DocumentProfile.self, from: data)
    }

    mutating func store(_ profile: DocumentProfile, revision: DocumentRevision) throws {
        if let directory, let file = location(revision) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(profile).write(to: file, options: .atomic)
        }
        profiles[revision] = profile
    }

    mutating func prune(keeping revisions: Set<DocumentRevision>) {
        profiles = profiles.filter { revisions.contains($0.key) }
        guard let directory, let files = try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil) else { return }
        let valid = Set(revisions.compactMap { location($0)?.lastPathComponent })
        for file in files where file.pathExtension == "plist" && !valid.contains(file.lastPathComponent) {
            if file.lastPathComponent.range(of: #"^[a-f0-9]{24}-[a-f0-9]{64}\.plist$"#, options: .regularExpression) != nil {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}
