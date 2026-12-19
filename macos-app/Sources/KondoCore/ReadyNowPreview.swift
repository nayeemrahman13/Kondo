import Foundation

/// One name-recognized file shown as a preview example. `id` is the file's catalog
/// id so two files with the same name render as distinct rows.
public struct RecognizedExample: Equatable, Sendable, Identifiable {
    public let id: String
    public let text: String

    init(fileID: String, text: String) {
        self.id = fileID
        self.text = text
    }
}

/// What Kondo's deterministic tier can already see in the working set before any model
/// has downloaded: rules, filename patterns, and byte hashing only. First-run setup
/// shows it during the model download so the wait demonstrates real value.
public struct ReadyNowPreview: Equatable, Sendable {
    public let installers: Int
    public let duplicates: Int
    public let recognizedDocuments: Int
    public let genericNames: Int
    public let recognizedExamples: [RecognizedExample]

    public var isEmpty: Bool {
        installers == 0 && duplicates == 0 && recognizedDocuments == 0 && genericNames == 0
    }

    /// Counts untagged findings across the working set; duplicates count across all
    /// files. Async and concurrent because duplicate detection hashes file bytes.
    @concurrent
    public static func build(files: [CatalogFile]) async -> ReadyNowPreview {
        var installers = 0
        var recognizedDocuments = 0
        var genericNames = 0
        var recognizedExamples: [RecognizedExample] = []
        for file in files.sorted(by: { $0.modified > $1.modified }) {
            guard file.tags.isEmpty else { continue }
            if FileExtensionSets.installers.contains(file.url.pathExtension.lowercased()) {
                installers += 1
            } else if let docType = DocumentType.infer(fileName: file.name).first {
                recognizedDocuments += 1
                if recognizedExamples.count < 2 {
                    recognizedExamples.append(
                        RecognizedExample(fileID: file.id, text: "\(file.name) → \(docType.displayName)"))
                }
            } else if FileOrganizer.isGenericFilename(file.url.deletingPathExtension().lastPathComponent) {
                genericNames += 1
            }
        }
        let duplicates = await LifecycleReview.exactDuplicateCount(files: files)
        return ReadyNowPreview(
            installers: installers,
            duplicates: duplicates,
            recognizedDocuments: recognizedDocuments,
            genericNames: genericNames,
            recognizedExamples: recognizedExamples
        )
    }
}
