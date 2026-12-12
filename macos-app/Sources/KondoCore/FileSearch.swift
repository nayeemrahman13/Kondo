import Foundation

public struct FileSearch: Sendable {
    public let terms: [String]
    private let interval: DateInterval?
    private let extensions: Set<String>
    private let phrase: String

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    public init(_ query: String, now: Date = Date(), calendar: Calendar = .current) {
        var text = " " + Self.normalize(query) + " "
        var range: DateInterval?
        for (label, unit, offset) in [
            ("last month", Calendar.Component.month, -1), ("this month", .month, 0),
            ("last week", .weekOfYear, -1), ("this week", .weekOfYear, 0),
            ("yesterday", .day, -1), ("today", .day, 0)
        ] where text.contains(" \(label) ") {
            if let date = calendar.date(byAdding: unit, value: offset, to: now) {
                range = calendar.dateInterval(of: unit, for: date)
                text = text.replacingOccurrences(of: " \(label) ", with: " ")
            }
            break
        }
        interval = range
        var types = Set<String>()
        var words: [String] = []
        for word in text.split(separator: " ").map(String.init) {
            switch word {
            case "the", "from", "that", "my", "about", "recent", "latest", "most", "with", "last", "in": continue
            case "pdf", "pdfs": types.insert("pdf")
            case "image", "images", "photos": types.formUnion(FileExtensionSets.images)
            case "screenshots", "receipts", "invoices", "resumes": words.append(String(word.dropLast()))
            default: words.append(word)
            }
        }
        if words.isEmpty && types.isEmpty && range == nil {
            words = text.split(separator: " ").map(String.init)
        }
        terms = words
        phrase = words.joined(separator: " ")
        extensions = types
    }

    public func results(in files: [CatalogFile], contentHits: Set<String> = [], limit: Int = 40) -> [CatalogFile] {
        var ranked: [(file: CatalogFile, score: Int)] = []
        for file in files {
            if Task.isCancelled { return [] }
            if let interval, file.modified < interval.start || file.modified >= interval.end { continue }
            if !extensions.isEmpty && !extensions.contains(file.url.pathExtension.lowercased()) { continue }
            var score = 0
            if !terms.isEmpty {
                let name = Self.normalize(file.name)
                let labels = Self.normalize((file.tags + file.keywords + [file.url.deletingLastPathComponent().lastPathComponent]).joined(separator: " "))
                let matched = terms.allSatisfy { name.contains($0) || labels.contains($0) }
                guard matched || contentHits.contains(file.id) else { continue }
                if matched {
                    score = terms.filter { name.contains($0) }.count * 2 + 1
                    if name.hasPrefix(phrase) { score += 3 }
                }
            }
            ranked.append((file, score))
        }
        ranked.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.file.modified != $1.file.modified { return $0.file.modified > $1.file.modified }
            return $0.file.id < $1.file.id
        }
        return ranked.prefix(max(0, limit)).map(\.file)
    }
}
