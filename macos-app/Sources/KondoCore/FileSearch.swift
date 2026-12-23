import Foundation

public struct FileSearch: Sendable {
    public let terms: [String]
    private let interval: DateInterval?
    private let extensions: Set<String>
    private let phrase: String
    private let actionFilter: ActionObligation?

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    public init(_ query: String, now: Date = Date(), calendar: Calendar = .current) {
        let normalized = Self.normalize(query)
        actionFilter = ActionObligation.inferFromQuery(normalized)
        var text = " " + normalized + " "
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

    public func results(
        in files: [CatalogFile],
        contentHits: Set<String> = [],
        intent: DocumentIntent? = nil,
        rerankScores: [String: Double] = [:],
        semanticScores: [String: Double] = [:],
        limit: Int = 40
    ) -> [CatalogFile] {
        let tokens = terms.map(DocumentProfile.tokens)
        var ranked: [(file: CatalogFile, score: Int)] = []
        var semanticOnly: [(file: CatalogFile, similarity: Double)] = []
        for file in files {
            if Task.isCancelled { return [] }
            if let interval, file.modified < interval.start || file.modified >= interval.end { continue }
            if !extensions.isEmpty && !extensions.contains(file.url.pathExtension.lowercased()) { continue }
            var score = 0
            var includeInCurrentRanking = terms.isEmpty
            if !terms.isEmpty {
                let name = Self.normalize(file.name)
                let parent = file.url.deletingLastPathComponent().lastPathComponent
                let actionNames = file.profile?.actions.map(\.displayName) ?? []
                let descriptors = [parent, file.profile?.type?.displayName ?? "", file.profile?.category ?? ""] + actionNames
                let labels = Self.normalize((file.tags + file.keywords + descriptors).joined(separator: " "))
                var matched = 0
                for (i, word) in terms.enumerated() {
                    if name.contains(word) {
                        score += 3
                    } else if labels.contains(word) {
                        score += 2
                    } else if (file.profile?.overlap(tokens[i]) ?? 0) > 0 {
                        score += 1
                    } else {
                        continue
                    }
                    matched += 1
                }
                let semantic = file.profile.flatMap { intent?.score($0) } ?? 0
                let actionMatch = actionFilter.map { file.profile?.actions.contains($0) == true } ?? false
                let exact = matched == terms.count
                includeInCurrentRanking = exact || contentHits.contains(file.id) || semantic > 0 || actionMatch
                if includeInCurrentRanking {
                    if name.hasPrefix(phrase) { score += 12 }
                    if exact { score += 8 }
                    if contentHits.contains(file.id) { score += 5 }
                    if actionMatch { score += 6 }
                    score += semantic
                }
            }
            if let rerank = rerankScores[file.id], rerank.isFinite {
                score += Int((rerank * 12.0).rounded())
                includeInCurrentRanking = true
            }
            if includeInCurrentRanking {
                ranked.append((file, score))
            } else if let similarity = semanticScores[file.id], similarity.isFinite {
                semanticOnly.append((file, similarity))
            }
        }
        ranked.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.file.modified != $1.file.modified { return $0.file.modified > $1.file.modified }
            return $0.file.id < $1.file.id
        }
        let current = ranked.map(\.file)
        guard !semanticOnly.isEmpty else {
            return Array(current.prefix(max(0, limit)))
        }
        semanticOnly.sort {
            if $0.similarity != $1.similarity { return $0.similarity > $1.similarity }
            if $0.file.modified != $1.file.modified { return $0.file.modified > $1.file.modified }
            return $0.file.id < $1.file.id
        }
        let currentIDs = Set(current.map(\.id))
        let additions = semanticOnly.filter { !currentIDs.contains($0.file.id) }.map(\.file)
        return Array((current + additions).prefix(max(0, limit)))
    }
}
