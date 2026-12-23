import Foundation
import OSLog

public protocol SemanticEmbeddingEngine: Sendable {
    var isModelReady: Bool { get }
    func embedQuery(_ query: String) async throws -> [Float]
    func embedDocument(fileName: String, text: String) async throws -> [Float]
}

public enum SemanticSearch {
    public static let embeddingDimensions = 768
    public static let minimumSimilarity = 0.25

    public static func queryInput(_ query: String) -> String {
        "task: search result | query: \(String(query.prefix(1500)))"
    }

    public static func documentInput(fileName: String, text: String) -> String {
        let base = fileName.replacingOccurrences(of: #"\.[^.]*$"#, with: "", options: .regularExpression)
        let title = base.replacingOccurrences(of: #"[-_]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = title.isEmpty ? "none" : title
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return "title: \(cleanTitle) | text: \(cleanText.isEmpty ? cleanTitle : cleanText)"
    }

    public static func normalized(_ vector: [Double]) -> [Float] {
        let norm = sqrt(vector.reduce(0.0) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0 else { return [] }
        return vector.map { Float($0 / norm) }
    }

    public static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        var dot = 0.0
        var leftNorm = 0.0
        var rightNorm = 0.0
        for index in lhs.indices {
            let left = Double(lhs[index])
            let right = Double(rhs[index])
            dot += left * right
            leftNorm += left * left
            rightNorm += right * right
        }
        let denominator = sqrt(leftNorm) * sqrt(rightNorm)
        guard denominator.isFinite, denominator > 0 else { return 0 }
        return dot / denominator
    }

    public static func scores(queryEmbedding: [Float], files: [CatalogFile]) -> [String: Double] {
        guard queryEmbedding.count == embeddingDimensions else { return [:] }
        var result: [String: Double] = [:]
        for file in files {
            guard let embedding = file.profile?.semanticEmbedding,
                  embedding.count == queryEmbedding.count else { continue }
            let similarity = cosineSimilarity(queryEmbedding, embedding)
            if similarity.isFinite, similarity >= minimumSimilarity {
                result[file.id] = similarity
            }
        }
        return result
    }
}

public actor LlamaEmbeddingEngine: SemanticEmbeddingEngine {
    private static let logger = Logger(subsystem: "com.kondo.app", category: "LlamaEmbeddingEngine")

    private struct EmbeddingRequest: Encodable {
        let input: String
    }

    private struct EmbeddingResponse: Decodable {
        let embedding: [[Double]]
    }

    private let modelsDirectory: URL
    private let port: Int
    private let idleTimeoutSeconds: Double
    private let binary: URL?
    private var process: Process?
    private var idleTask: Task<Void, Never>?
    private var idleGeneration: UInt64 = 0
    private var pressureMonitor: DispatchSourceMemoryPressure?
    private var underPressure = false
    private var closed = false
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Error>] = []
    var isRunning: Bool { process?.isRunning == true }

    public nonisolated var isModelReady: Bool {
        ModelSpec.embeddingFile.isComplete(in: modelsDirectory)
    }

    public init(
        modelsDirectory: URL = KondoPaths.modelsDirectory,
        port: Int = 18_422,
        idleTimeoutSeconds: Double = 30
    ) {
        self.init(modelsDirectory: modelsDirectory, port: port,
                  idleTimeoutSeconds: idleTimeoutSeconds, binary: LlamaServerEngine.locateLlamaServerBinary())
    }

    init(modelsDirectory: URL, port: Int, idleTimeoutSeconds: Double, binary: URL?) {
        self.modelsDirectory = modelsDirectory
        self.port = port
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.binary = binary
    }

    public func embedQuery(_ query: String) async throws -> [Float] {
        try await embed(SemanticSearch.queryInput(query))
    }

    public func embedDocument(fileName: String, text: String) async throws -> [Float] {
        try await embed(SemanticSearch.documentInput(fileName: fileName, text: text))
    }

    private func embed(_ input: String) async throws -> [Float] {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        if busy {
            try await withCheckedThrowingContinuation { waiters.append($0) }
        }
        busy = true
        defer { finishRequest() }
        guard !closed else { throw CancellationError() }
        try Task.checkCancellation()
        cancelIdleTimer()
        startPressureMonitor()
        try await ensureRunning()
        try Task.checkCancellation()

        let url = URL(string: "http://127.0.0.1:\(port)/embedding")!
        var candidate = input
        var inputTooLarge: DecisionEngineError?
        for _ in 0..<5 {
            do {
                return try await requestEmbedding(candidate, url: url)
            } catch DecisionEngineError.httpError(let code, let body)
                        where code == 400 && body.contains("too large") {
                inputTooLarge = .httpError(code, body)
                let shortened = max(128, candidate.count / 2)
                guard shortened < candidate.count else { break }
                candidate = String(candidate.prefix(shortened))
            }
        }
        throw inputTooLarge ?? DecisionEngineError.serverStartFailed("Embedding input exceeded the server context")
    }

    private func requestEmbedding(_ input: String, url: URL) async throws -> [Float] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        request.httpBody = try JSONEncoder().encode(EmbeddingRequest(input: input))

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DecisionEngineError.serverStartFailed("Non-HTTP response from embedding server")
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw DecisionEngineError.httpError(http.statusCode, body)
        }
        let decoded = try JSONDecoder().decode([EmbeddingResponse].self, from: data)
        guard let vector = decoded.first?.embedding.first else {
            throw DecisionEngineError.serverStartFailed("Embedding server returned no vector")
        }
        let normalized = SemanticSearch.normalized(vector)
        guard normalized.count == SemanticSearch.embeddingDimensions else {
            throw DecisionEngineError.serverStartFailed("Embedding server returned \(normalized.count) dimensions")
        }
        return normalized
    }

    private func finishRequest() {
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
            return
        }
        busy = false
        guard isRunning else { return }
        if underPressure {
            stopServer()
        } else {
            scheduleIdleShutdown()
        }
    }

    public func shutdown() {
        closed = true
        for waiter in waiters { waiter.resume(throwing: CancellationError()) }
        waiters.removeAll()
        pressureMonitor?.cancel()
        pressureMonitor = nil
        underPressure = false
        stopServer()
    }

    private func stopServer() {
        cancelIdleTimer()
        if let proc = process, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        process = nil
    }

    private func startPressureMonitor() {
        guard pressureMonitor == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical])
        source.setEventHandler { [weak self, weak source = source as AnyObject] in
            guard let source = source as? DispatchSourceMemoryPressure else { return }
            let elevated = !source.data.intersection([.warning, .critical]).isEmpty
            Task { await self?.handleMemoryPressure(elevated) }
        }
        pressureMonitor = source
        source.activate()
    }

    func handleMemoryPressure(_ elevated: Bool) {
        underPressure = elevated
        if elevated && !busy { stopServer() }
    }

    private func ensureRunning() async throws {
        if isRunning { return }
        guard let binary else { throw DecisionEngineError.binaryNotFound }
        let modelURL = modelsDirectory.appendingPathComponent(ModelSpec.embeddingFile.fileName)
        guard ModelSpec.embeddingFile.isComplete(in: modelsDirectory) else {
            throw DecisionEngineError.modelNotDownloaded
        }

        stopServer()
        let proc = Process()
        proc.executableURL = binary
        // llama.cpp rejects one pooled input longer than the physical batch,
        // so the batch must cover the whole 2,048-token embedding context.
        proc.arguments = [
            "-m", modelURL.path, "--host", "127.0.0.1", "--port", "\(port)",
            "--embeddings", "-np", "1", "-c", "2048", "-b", "2048", "-ub", "2048",
        ]
        let helpers = binary.deletingLastPathComponent()
        var environment = ProcessInfo.processInfo.environment
        environment["GGML_BACKEND_DIR"] = helpers.path
        let metal = helpers.appendingPathComponent("libggml-metal.so")
        if FileManager.default.isReadableFile(atPath: metal.path) {
            environment["GGML_BACKEND_PATH"] = metal.path
        }
        proc.environment = environment
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            throw DecisionEngineError.serverStartFailed(error.localizedDescription)
        }
        process = proc
        var ready = false
        defer {
            if !ready && process === proc { stopServer() }
        }

        let healthURL = URL(string: "http://127.0.0.1:\(port)/health")!
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if !proc.isRunning {
                throw DecisionEngineError.serverStartFailed("embedding server exited early with status \(proc.terminationStatus)")
            }
            if let (_, response) = try? await URLSession.shared.data(from: healthURL),
               let http = response as? HTTPURLResponse,
               http.statusCode == 200 {
                guard process === proc, proc.isRunning else { throw CancellationError() }
                ready = true
                Self.logger.info("embedding server healthy on port \(self.port)")
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw DecisionEngineError.serverStartFailed("Timed out waiting for embedding server /health")
    }

    private func cancelIdleTimer() {
        idleGeneration &+= 1
        idleTask?.cancel()
        idleTask = nil
    }

    private func scheduleIdleShutdown() {
        cancelIdleTimer()
        let generation = idleGeneration
        let timeout = idleTimeoutSeconds
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            await self?.expireIfIdle(generation)
        }
    }

    private func expireIfIdle(_ generation: UInt64) {
        if generation == idleGeneration && !busy { stopServer() }
    }
}
