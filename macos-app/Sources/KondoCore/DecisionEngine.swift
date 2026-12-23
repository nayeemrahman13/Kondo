import CryptoKit
import Foundation
import OSLog

public enum SystemOneQuestion: Encodable, Sendable {
    case choice(instructions: String, criteria: [String: String])
    case noul(instructions: String)
    /// Ordered levels, lowest first. d1 accepts 2 to 10 levels.
    case score(instructions: String, levels: [String])

    private enum CodingKeys: String, CodingKey {
        case type
        case instructions
        case criteria
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .choice(let instructions, let criteria):
            try container.encode("choice", forKey: .type)
            try container.encode(instructions, forKey: .instructions)
            try container.encode(criteria, forKey: .criteria)
        case .noul(let instructions):
            try container.encode("noul", forKey: .type)
            try container.encode(instructions, forKey: .instructions)
        case .score(let instructions, let levels):
            try container.encode("score", forKey: .type)
            try container.encode(instructions, forKey: .instructions)
            try container.encode(levels, forKey: .criteria)
        }
    }
}

public struct SystemOneRequest: Encodable, Sendable {
    public let state: String
    public let questions: [String: SystemOneQuestion]
    public let images: [String]?

    public init(state: String, questions: [String: SystemOneQuestion], images: [String]? = nil) {
        self.state = state
        self.questions = questions
        self.images = images
    }
}

public struct SystemOneAnswer: Codable, Sendable, Equatable {
    public let choice: String?
    public let confidence: Double?
    public let probabilities: [String: Double]?
    public let value: Bool?
    public let noul: Double?
    public let score: Double?

    public init(
        choice: String? = nil,
        confidence: Double? = nil,
        probabilities: [String: Double]? = nil,
        value: Bool? = nil,
        noul: Double? = nil,
        score: Double? = nil
    ) {
        self.choice = choice
        self.confidence = confidence
        self.probabilities = probabilities
        self.value = value
        self.noul = noul
        self.score = score
    }

    public var isAffirmative: Bool {
        if let value { return value }
        if let noul { return noul >= 0.5 }
        return false
    }

    public var effectiveConfidence: Double {
        if let confidence { return confidence }
        if let noul { return noul }
        return 0.0
    }

    /// Probability-weighted level on a 0...1 scale for a `.score` question with `levelCount` levels.
    public func normalizedScore(levelCount: Int) -> Double? {
        guard levelCount >= 2 else { return nil }
        let top = Double(levelCount - 1)
        if let probabilities, !probabilities.isEmpty {
            var total = 0.0, weighted = 0.0
            for (key, p) in probabilities {
                guard let level = Int(key), (0..<levelCount).contains(level), p.isFinite, p >= 0 else { return nil }
                total += p
                weighted += p * Double(level)
            }
            guard total > 0 else { return nil }
            return weighted / total / top
        }
        guard let score, score.isFinite, (0...top).contains(score) else { return nil }
        return score / top
    }
}

public struct SystemOneResponse: Codable, Sendable, Equatable {
    public let answers: [String: SystemOneAnswer]
    public let latencyMs: Double?

    public init(answers: [String: SystemOneAnswer], latencyMs: Double? = nil) {
        self.answers = answers
        self.latencyMs = latencyMs
    }

    private enum CodingKeys: String, CodingKey {
        case answers
        case latencyMs = "latency_ms"
    }
}

public protocol DecisionEngine: Sendable {
    func decide(
        state: String,
        questions: [String: SystemOneQuestion],
        images: [String]
    ) async throws -> SystemOneResponse
}

public struct ModelFileSpec: Sendable, Equatable {
    public let fileName: String
    public let downloadURL: URL
    public let expectedBytes: Int64
    let sha256: String?

    public init(fileName: String, downloadURL: URL, expectedBytes: Int64, sha256: String? = nil) {
        self.fileName = fileName
        self.downloadURL = downloadURL
        self.expectedBytes = expectedBytes
        self.sha256 = sha256
    }

    func isComplete(in directory: URL) -> Bool {
        let url = directory.appendingPathComponent(fileName)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return attrs[.type] as? FileAttributeType == .typeRegular
            && (attrs[.size] as? NSNumber)?.int64Value == expectedBytes
    }
}

public enum ModelSpec {
    private static let baseURL = URL(string: "https://huggingface.co/LiquidAI/d1-2B-GGUF/resolve/4a181094d1b6addfaa3a0956f78e7ab2aa406a0c/")!
    public static let modelFile = ModelFileSpec(
        fileName: "d1-2B-Q4_K_M.gguf",
        downloadURL: baseURL.appendingPathComponent("d1-2B-Q4_K_M.gguf"),
        expectedBytes: 1_099_629_888,
        sha256: "adca5789ad30ae6027e8e936749bb9f19673097492ab26fa1c5b69643ca50b4b"
    )

    public static let mmprojFile = ModelFileSpec(
        fileName: "mmproj-d1-2B-Q8_0.gguf",
        downloadURL: baseURL.appendingPathComponent("mmproj-d1-2B-Q8_0.gguf"),
        expectedBytes: 203_031_584,
        sha256: "62cc6d74fd1e5b1d6b48518566bf4c0cfd2468079a0c096ea323b74eed01e0d1"
    )

    private static let embeddingBaseURL = URL(string: "https://huggingface.co/ggml-org/embeddinggemma-300M-qat-q4_0-GGUF/resolve/8dd0ca2a66a8f14470acb0e2a71f801afbc5fb73/")!
    public static let embeddingFile = ModelFileSpec(
        fileName: "embeddinggemma-300M-qat-Q4_0.gguf",
        downloadURL: embeddingBaseURL.appendingPathComponent("embeddinggemma-300M-qat-Q4_0.gguf"),
        expectedBytes: 277_852_192,
        sha256: "50d28e22432a148f6f8a86eab3700f92add5d1f54baf7790675a2a4dadbccf26"
    )
}

public struct ModelDownloadProgress: Sendable, Equatable {
    public let currentFile: String
    public let bytesDownloaded: Int64
    public let totalBytes: Int64

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesDownloaded) / Double(totalBytes)))
    }
}

public enum DecisionEngineError: Error, LocalizedError, Sendable {
    case binaryNotFound
    case modelNotDownloaded
    case serverStartFailed(String)
    case httpError(Int, String)
    case downloadFailed(String)

    /// Shown to people, so it talks about organizing and setup, never the model or engine.
    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            "Part of Kondo is missing. Reinstall Kondo to fix it."
        case .modelNotDownloaded:
            "Kondo is still getting ready to organize."
        case .serverStartFailed:
            "Kondo couldn’t start organizing. Quit and reopen Kondo."
        case .httpError:
            "Kondo ran into a problem while organizing. Try again."
        case .downloadFailed:
            "Setup didn’t finish. Check your internet connection and try again."
        }
    }

    /// Specifics for logs; never shown in the UI.
    public var technicalDetail: String {
        switch self {
        case .binaryNotFound: "llama-server binary not found"
        case .modelNotDownloaded: "model files not downloaded"
        case .serverStartFailed(let msg): "llama-server failed to start: \(msg)"
        case .httpError(let code, let body): "llama-server HTTP \(code): \(body)"
        case .downloadFailed(let msg): "model download failed: \(msg)"
        }
    }
}

public actor ModelManager {
    private static let logger = Logger(subsystem: "com.kondo.app", category: "ModelManager")
    public let modelsDirectory: URL

    public init(modelsDirectory: URL = KondoPaths.modelsDirectory) {
        self.modelsDirectory = modelsDirectory
    }

    public var modelFileURL: URL {
        modelsDirectory.appendingPathComponent(ModelSpec.modelFile.fileName)
    }

    public var mmprojFileURL: URL {
        modelsDirectory.appendingPathComponent(ModelSpec.mmprojFile.fileName)
    }

    public nonisolated func isModelReady() -> Bool {
        ModelSpec.modelFile.isComplete(in: modelsDirectory)
    }

    public nonisolated func isVisionReady() -> Bool {
        ModelSpec.mmprojFile.isComplete(in: modelsDirectory)
    }

    public nonisolated func isEmbeddingReady() -> Bool {
        ModelSpec.embeddingFile.isComplete(in: modelsDirectory)
    }

    public func downloadModels(
        onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void
    ) async throws {
        do {
            try await download(files: [ModelSpec.modelFile, ModelSpec.embeddingFile], onProgress: onProgress)
        } catch {
            if error is CancellationError { throw error }
            // Semantic recall is additive. Never leave tagging unable to start because its
            // optional second model failed after d1 finished; startup prefetch retries it.
            guard ModelSpec.modelFile.isComplete(in: modelsDirectory), !ModelSpec.embeddingFile.isComplete(in: modelsDirectory) else { throw error }
            Self.logger.warning("Embedding model download failed after d1 completed; semantic search will retry in the background")
        }
    }

    public func downloadEmbeddingModel(
        onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void = { _ in }
    ) async throws {
        try await download(files: [ModelSpec.embeddingFile], onProgress: onProgress)
    }

    public func downloadVisionModel(
        onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void = { _ in }
    ) async throws {
        try await download(files: [ModelSpec.mmprojFile], onProgress: onProgress)
    }

    private func download(
        files: [ModelFileSpec],
        onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void
    ) async throws {
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        let totalBytes = files.reduce(Int64(0)) { $0 + $1.expectedBytes }

        var completedBytes: Int64 = 0
        for spec in files {
            let dest = modelsDirectory.appendingPathComponent(spec.fileName)
            if spec.isComplete(in: modelsDirectory) {
                completedBytes += spec.expectedBytes
                onProgress(ModelDownloadProgress(
                    currentFile: spec.fileName,
                    bytesDownloaded: completedBytes,
                    totalBytes: totalBytes
                ))
                continue
            }

            let partURL = modelsDirectory.appendingPathComponent("\(spec.fileName).part")
            if unlink(partURL.path) != 0 && errno != ENOENT {
                throw CocoaError(.fileWriteUnknown)
            }
            try Data().write(to: partURL, options: .withoutOverwriting)
            defer { unlink(partURL.path) }

            let (bytesStream, response) = try await URLSession.shared.bytes(from: spec.downloadURL)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.expectedContentLength < 0 || http.expectedContentLength == spec.expectedBytes else {
                throw DecisionEngineError.downloadFailed("HTTP error downloading \(spec.fileName)")
            }

            let handle = try FileHandle(forWritingTo: partURL)
            defer { try? handle.close() }

            var digest = SHA256()
            var buffer = Data()
            buffer.reserveCapacity(262_144)
            var fileDownloaded: Int64 = 0
            var lastReported: Int64 = 0

            for try await byte in bytesStream {
                buffer.append(byte)
                if buffer.count >= 262_144 {
                    guard fileDownloaded + Int64(buffer.count) <= spec.expectedBytes else {
                        throw DecisionEngineError.downloadFailed("Oversized file: \(spec.fileName)")
                    }
                    digest.update(data: buffer)
                    try handle.write(contentsOf: buffer)
                    fileDownloaded += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    if fileDownloaded - lastReported >= 1_048_576 {
                        lastReported = fileDownloaded
                        onProgress(ModelDownloadProgress(
                            currentFile: spec.fileName,
                            bytesDownloaded: completedBytes + fileDownloaded,
                            totalBytes: totalBytes
                        ))
                    }
                }
            }
            if !buffer.isEmpty {
                digest.update(data: buffer)
                try handle.write(contentsOf: buffer)
                fileDownloaded += Int64(buffer.count)
            }
            try handle.close()

            let checksum = digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard fileDownloaded == spec.expectedBytes, checksum == spec.sha256 else {
                throw DecisionEngineError.downloadFailed("Invalid content: \(spec.fileName)")
            }
            if FileManager.default.fileExists(atPath: dest.path) {
                guard try dest.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw CocoaError(.fileWriteFileExists)
                }
                _ = try FileManager.default.replaceItemAt(dest, withItemAt: partURL)
            } else {
                try FileManager.default.moveItem(at: partURL, to: dest)
            }
            completedBytes += fileDownloaded
            onProgress(ModelDownloadProgress(
                currentFile: spec.fileName,
                bytesDownloaded: completedBytes,
                totalBytes: totalBytes
            ))
        }
    }
}

public actor LlamaServerEngine: DecisionEngine {
    private static let logger = Logger(subsystem: "com.kondo.app", category: "LlamaServerEngine")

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
    private(set) var visionLoaded = false
    var isRunning: Bool { process?.isRunning == true }

    public init(
        modelsDirectory: URL = KondoPaths.modelsDirectory,
        port: Int = 18_421,
        idleTimeoutSeconds: Double? = nil
    ) {
        self.init(modelsDirectory: modelsDirectory, port: port,
                  idleTimeoutSeconds: idleTimeoutSeconds, binary: Self.locateLlamaServerBinary())
    }

    init(modelsDirectory: URL, port: Int, idleTimeoutSeconds: Double?, binary: URL?) {
        self.modelsDirectory = modelsDirectory
        self.port = port
        self.binary = binary
        self.idleTimeoutSeconds = idleTimeoutSeconds ?? Self.idleSeconds(
            physicalMemory: ProcessInfo.processInfo.physicalMemory
        )
    }

    static func idleSeconds(physicalMemory: UInt64) -> Double {
        let gib: UInt64 = 1 << 30
        return switch physicalMemory {
        case ...(8 * gib): 30
        case ...(16 * gib): 120
        default: 300
        }
    }

    public static func locateLlamaServerBinary() -> URL? {
        let fm = FileManager.default
        if let bundleHelpers = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/llama-server") as URL?,
           fm.isExecutableFile(atPath: bundleHelpers.path) {
            return bundleHelpers
        }
        let candidates = [
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/llama-server"
                if fm.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return nil
    }

    public func decide(
        state: String,
        questions: [String: SystemOneQuestion],
        images: [String] = []
    ) async throws -> SystemOneResponse {
        // Actors can accept another call while awaiting startup or an HTTP response.
        // Only one request may own the server, including during a vision upgrade.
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
        try await ensureRunning(needsVision: !images.isEmpty)
        try Task.checkCancellation()

        let url = URL(string: "http://127.0.0.1:\(port)/v1/systemone")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 60

        let payload = SystemOneRequest(
            state: state,
            questions: questions,
            images: images.isEmpty ? nil : images
        )
        // D1 tokenizes the question and criterion order. Keep it stable across launches.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        req.httpBody = try encoder.encode(payload)

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw DecisionEngineError.serverStartFailed("Non-HTTP response from llama-server")
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw DecisionEngineError.httpError(http.statusCode, body)
        }
        return try JSONDecoder().decode(SystemOneResponse.self, from: data)
    }

    /// Starts llama-server ahead of an anticipated request. A fresh download predicts an
    /// upload minutes later, so the picker should never pay the cold start in front of the
    /// user. No-op when a request is already in flight or the server is already healthy.
    /// Best-effort: any startup failure is swallowed and retried by the next real request.
    public func warmUp() async {
        guard !busy, !closed else { return }
        cancelIdleTimer()
        startPressureMonitor()
        _ = try? await ensureRunning(needsVision: false)
        scheduleIdleShutdown()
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

    /// Final shutdown. Late work from a cancelled search must not restart the helper.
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
        visionLoaded = false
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

    private func ensureRunning(needsVision: Bool) async throws {
        if isRunning && (!needsVision || visionLoaded) { return }
        guard let binary else { throw DecisionEngineError.binaryNotFound }
        let modelURL = modelsDirectory.appendingPathComponent(ModelSpec.modelFile.fileName)
        let mmprojURL = modelsDirectory.appendingPathComponent(ModelSpec.mmprojFile.fileName)
        let fm = FileManager.default
        guard fm.fileExists(atPath: modelURL.path) else {
            throw DecisionEngineError.modelNotDownloaded
        }
        if needsVision && !ModelSpec.mmprojFile.isComplete(in: modelsDirectory) {
            // The vision adapter is deferred out of first-launch setup; the first
            // image-bearing request fetches it once.
            Self.logger.info("Downloading vision adapter on first use")
            try await ModelManager(modelsDirectory: modelsDirectory).downloadVisionModel()
        }

        stopServer()
        let proc = Process()
        proc.executableURL = binary
        // System One requires the full input to fit a physical batch.
        var arguments = [
            "-m", modelURL.path, "--host", "127.0.0.1", "--port", "\(port)",
            "-np", "1", "-c", "8192", "-b", "8192", "-ub", "8192",
        ]
        if needsVision { arguments += ["--mmproj", mmprojURL.path] }
        proc.arguments = arguments
        let helpers = binary.deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment
        env["GGML_BACKEND_DIR"] = helpers.path
        let metal = helpers.appendingPathComponent("libggml-metal.so")
        if fm.isReadableFile(atPath: metal.path) {
            env["GGML_BACKEND_PATH"] = metal.path
        }
        proc.environment = env
        // Unconsumed pipes can fill and stall a long-lived server.
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            throw DecisionEngineError.serverStartFailed(error.localizedDescription)
        }
        self.process = proc
        var ready = false
        defer {
            if !ready && process === proc { stopServer() }
        }

        let healthURL = URL(string: "http://127.0.0.1:\(port)/health")!
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if !proc.isRunning {
                throw DecisionEngineError.serverStartFailed("llama-server exited early with status \(proc.terminationStatus)")
            }
            if let (_, resp) = try? await URLSession.shared.data(from: healthURL),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200 {
                guard process === proc, proc.isRunning else { throw CancellationError() }
                ready = true
                visionLoaded = needsVision
                Self.logger.info("llama-server healthy on port \(self.port)")
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }

        throw DecisionEngineError.serverStartFailed("Timed out waiting for llama-server /health")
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
