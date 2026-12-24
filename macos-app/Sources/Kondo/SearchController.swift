import AppKit
import Carbon.HIToolbox
import KondoCore
import SwiftUI

enum SearchShortcut: String, CaseIterable, Identifiable, Sendable {
    case controlOptionK = "ctrl_opt_k"
    case controlOptionF = "ctrl_opt_f"
    case optionShiftSpace = "opt_shift_space"
    case controlShiftSpace = "ctrl_shift_space"

    var id: String { rawValue }

    var displayLabel: String { keycaps.joined() }

    var keycaps: [String] {
        var keys: [String] = []
        if menuModifiers.contains(.control) { keys.append("⌃") }
        if menuModifiers.contains(.option) { keys.append("⌥") }
        if menuModifiers.contains(.shift) { keys.append("⇧") }
        keys.append(menuKeyEquivalent == " " ? "Space" : menuKeyEquivalent.uppercased())
        return keys
    }

    var spokenLabel: String {
        keycaps.map { ["⌃": "Control", "⌥": "Option", "⇧": "Shift"][$0] ?? $0 }.joined(separator: " ")
    }

    var menuKeyEquivalent: String {
        switch self {
        case .controlOptionK: "k"
        case .controlOptionF: "f"
        case .optionShiftSpace, .controlShiftSpace: " "
        }
    }

    var menuModifiers: NSEvent.ModifierFlags {
        switch self {
        case .controlOptionK, .controlOptionF: [.control, .option]
        case .optionShiftSpace: [.option, .shift]
        case .controlShiftSpace: [.control, .shift]
        }
    }

    var carbonKeyCode: UInt32 {
        switch self {
        case .controlOptionK: UInt32(kVK_ANSI_K)
        case .controlOptionF: UInt32(kVK_ANSI_F)
        case .optionShiftSpace, .controlShiftSpace: UInt32(kVK_Space)
        }
    }

    var carbonModifiers: UInt32 {
        var flags = 0
        if menuModifiers.contains(.control) { flags |= controlKey }
        if menuModifiers.contains(.option) { flags |= optionKey }
        if menuModifiers.contains(.shift) { flags |= shiftKey }
        return UInt32(flags)
    }
}

final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@Observable
final class SearchController: NSObject, NSWindowDelegate {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var panel: NSPanel?
    private var keyMonitor: Any?
    private(set) var registered = false
    private(set) var enabled = !UserDefaults.standard.bool(forKey: "disableSearchShortcut")
    private(set) var shortcut: SearchShortcut = UserDefaults.standard.string(forKey: "searchShortcut")
        .flatMap(SearchShortcut.init(rawValue:)) ?? .controlOptionK

    func start() {
        guard enabled, hotKey == nil else { return }
        if handler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                    id.signature == 0x4B4E444F, id.id == 1 else { return OSStatus(eventNotHandledErr) }
                Task { @MainActor in (NSApp.delegate as? KondoAppDelegate)?.toggleSearch() }
                return noErr
            }, 1, &type, nil, &handler)
            guard status == noErr else { return }
        }
        registered = RegisterEventHotKey(shortcut.carbonKeyCode, shortcut.carbonModifiers,
            EventHotKeyID(signature: 0x4B4E444F, id: 1), GetApplicationEventTarget(), 0, &hotKey) == noErr
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(!value, forKey: "disableSearchShortcut")
        if value { start() } else { stop() }
    }

    func setShortcut(_ newShortcut: SearchShortcut) {
        shortcut = newShortcut
        UserDefaults.standard.set(newShortcut.rawValue, forKey: "searchShortcut")
        if let hotKey {
            UnregisterEventHotKey(hotKey)
            self.hotKey = nil
        }
        registered = false
        if enabled { start() }
    }

    func stop() {
        dismiss()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
        registered = false
    }

    func toggle(state: AppState) {
        if panel != nil { dismiss(); return }
        let model = SearchModel(
            catalog: state.catalog,
            config: state.config,
            engine: state.isModelReady ? state.engine : nil,
            embedder: state.embeddingEngine,
            dismissedActionKeys: state.dismissedActionKeys,
            onDismissAction: { [weak state] file, action in
                state?.dismissActionItem(ActionItem(file: file, action: action))
            }
        )
        model.dismiss = { [weak self] in self?.dismiss() }
        let window = KeyablePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        window.title = "Find a File"
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.animationBehavior = .none
        window.contentView = NSHostingView(rootView: SearchPalette(model: model))
        window.setContentSize(NSSize(width: 640, height: 438))
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let area = screen.visibleFrame
            window.setFrameOrigin(CGPoint(x: area.midX - 320, y: area.minY + max(0, area.height - 438) * 0.62))
        }
        panel = window
        window.delegate = self
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            guard window?.isKeyWindow == true, !event.modifierFlags.contains(.control),
                  (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
            switch Int(event.keyCode) {
            case kVK_Escape: model.escape()
            case kVK_DownArrow: model.move(1)
            case kVK_UpArrow: model.move(-1)
            case kVK_Return, kVK_ANSI_KeypadEnter: model.open(reveal: event.modifierFlags.contains(.command))
            case kVK_ANSI_Y where event.modifierFlags.contains(.command): model.preview()
            case kVK_ANSI_D where event.modifierFlags.contains(.command): model.markSelectedDone()
            case kVK_Space where model.query.isEmpty || model.previewing || model.navigating: model.preview()
            default: return event
            }
            return nil
        }
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) { dismiss() }

    private func dismiss() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }
}

@Observable
final class SearchModel: NSObject {
    let catalog: FileCatalog
    let config: KondoConfig
    let engine: (any DecisionEngine)?
    let embedder: (any SemanticEmbeddingEngine)?
    var root: URL { config.watchDirectoryURL }
    private var semanticWork: Task<Void, Never>?
    private var intent: DocumentIntent?
    private var rerankScores: [String: Double] = [:]
    private var semanticScores: [String: Double] = [:]
    private var spotlightHits = Set<String>()
    var refining = false
    var query = "" { didSet { refresh() } }
    var results: [CatalogFile] = []
    var attentionFiles: [CatalogFile] = []
    var recentFiles: [CatalogFile] = []
    var selection: String?
    var previewing = false
    var navigating = false
    var loading = true
    var message: String?
    var dismiss: () -> Void = {}
    private var dismissedActionKeys: Set<String>
    private let onDismissAction: ((CatalogFile, ActionObligation) -> Void)?
    private var work: Task<Void, Never>?
    private var spotlightWork: Task<Void, Never>?
    private var metadata: NSMetadataQuery?
    private var generation = 0

    init(
        catalog: FileCatalog,
        config: KondoConfig,
        engine: (any DecisionEngine)?,
        embedder: (any SemanticEmbeddingEngine)? = nil,
        dismissedActionKeys: Set<String> = [],
        onDismissAction: ((CatalogFile, ActionObligation) -> Void)? = nil
    ) {
        self.catalog = catalog
        self.config = config
        self.engine = engine
        self.embedder = embedder
        self.dismissedActionKeys = dismissedActionKeys
        self.onDismissAction = onDismissAction
    }

    func activeAttentionObligation(for file: CatalogFile) -> ActionObligation? {
        guard let actions = file.profile?.actions, !actions.isEmpty else { return nil }
        for obligation in [ActionObligation.needsAction, .reimbursable] where actions.contains(obligation) {
            if !dismissedActionKeys.contains("\(file.revisionKey):\(obligation.rawValue)") {
                return obligation
            }
        }
        return nil
    }

    func markSelectedDone() {
        guard let file = selected, let action = activeAttentionObligation(for: file) else { return }
        dismissedActionKeys.insert("\(file.revisionKey):\(action.rawValue)")
        onDismissAction?(file, action)
        message = "Marked \(file.name) done"
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let currentIndex = results.firstIndex { $0.id == file.id } ?? 0
            attentionFiles.removeAll { $0.id == file.id }
            if !recentFiles.contains(where: { $0.id == file.id }) {
                recentFiles = ([file] + recentFiles).sorted { $0.modified > $1.modified }
            }
            results = attentionFiles + recentFiles
            if results.isEmpty {
                selection = nil
            } else {
                selection = results[min(currentIndex, results.count - 1)].id
            }
        }
    }

    var selected: CatalogFile? { results.first { $0.id == selection } }

    func stop() {
        generation += 1
        work?.cancel()
        spotlightWork?.cancel()
        semanticWork?.cancel()
        intent = nil
        rerankScores.removeAll()
        semanticScores.removeAll()
        spotlightHits.removeAll()
        refining = false
        metadata?.stop()
        NotificationCenter.default.removeObserver(self)
        metadata = nil
    }

    func refresh() {
        stop()
        message = nil
        previewing = false
        navigating = false
        selection = nil
        loading = true
        let request = FileSearch(query)
        rank(request)
        guard !request.terms.isEmpty, request.terms.count <= 12 else { return }
        spotlightWork = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
            self?.searchContent(request)
        }
        let decisionEngine = engine
        let embeddingEngine = embedder
        guard decisionEngine != nil || embeddingEngine != nil, request.terms.count >= 2 else { return }
        semanticWork = Task { [weak self, catalog, config, generation, query, decisionEngine, embeddingEngine] in
            self?.refining = true
            defer {
                if let self, self.generation == generation {
                    self.refining = false
                }
            }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            let files = await catalog.snapshot()
            guard !Task.isCancelled, self?.generation == generation else { return }

            let hasProfiles = files.contains(where: { $0.profile != nil })
            let intentTask: Task<DocumentIntent?, Never>?
            if let decisionEngine, hasProfiles {
                intentTask = Task { await DocumentIntent.interpret(query, config: config, engine: decisionEngine) }
            } else {
                intentTask = nil
            }
            defer { intentTask?.cancel() }

            var embeddingScores: [String: Double] = [:]
            if let embeddingEngine, embeddingEngine.isModelReady,
               files.contains(where: { $0.profile?.semanticEmbedding != nil }) {
                do {
                    let vector = try await embeddingEngine.embedQuery(query)
                    embeddingScores = SemanticSearch.scores(queryEmbedding: vector, files: files)
                } catch is CancellationError {
                    return
                } catch {
                    embeddingScores = [:]
                }
            }
            guard !Task.isCancelled, self?.generation == generation else { return }
            if !embeddingScores.isEmpty {
                self?.semanticScores = embeddingScores
                self?.rank(request)
            }

            let initialCurrent = FileSearch(query).results(
                in: files,
                contentHits: self?.spotlightHits ?? [],
                limit: CandidateReranker.maxCandidates
            )
            let initialMatches = Self.preliminaryCandidates(
                current: initialCurrent,
                files: files,
                semanticScores: embeddingScores,
                limit: CandidateReranker.maxCandidates
            )
            guard let engine = decisionEngine, hasProfiles || initialMatches.count >= 2 else { return }
            self?.refining = true
            let suggestion = await intentTask?.value
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            self.intent = suggestion
            let currentPreliminary = FileSearch(query).results(
                in: files,
                contentHits: self.spotlightHits,
                intent: suggestion,
                limit: CandidateReranker.maxCandidates
            )
            let preliminary = Self.preliminaryCandidates(
                current: currentPreliminary,
                files: files,
                semanticScores: embeddingScores,
                limit: CandidateReranker.maxCandidates
            )
            var scores: [String: Double] = [:]
            if preliminary.count >= 2 {
                scores = await CandidateReranker.rerank(
                    query: query,
                    candidates: preliminary,
                    engine: engine,
                    allowSensitiveContent: false
                )
            }
            guard !Task.isCancelled, self.generation == generation else { return }
            self.refining = false
            self.rerankScores = scores
            if suggestion != nil || !scores.isEmpty || !embeddingScores.isEmpty { self.rank(request) }
        }
    }

    private func searchContent(_ request: FileSearch) {
        let search = NSMetadataQuery()
        // Content search must span every capture root, matching the filename/tag/profile
        // search the UI already promises ("one local index across these folders").
        search.searchScopes = [root.path]
            + config.captureDirectoryURLs.filter { $0 != root }.map(\.path)
        let predicates = request.terms.map {
            NSPredicate(format: "kMDItemTextContent CONTAINS[cd] %@", $0)
        }
        search.predicate = predicates.dropFirst().reduce(predicates[0]) {
            NSCompoundPredicate(andPredicateWithSubpredicates: [$0, $1])
        }
        NotificationCenter.default.addObserver(self, selector: #selector(finished(_:)),
            name: .NSMetadataQueryDidFinishGathering, object: search)
        metadata = search
        if !search.start() {
            metadata = nil
        } else if results.isEmpty {
            loading = true
        }
    }

    @objc private func finished(_ note: Notification) {
        guard let metadata, note.object as? NSMetadataQuery === metadata else { return }
        metadata.stop()
        let paths = Set(metadata.results.compactMap { ($0 as? NSMetadataItem)?.value(forAttribute: NSMetadataItemPathKey) as? String })
        self.metadata = nil
        spotlightHits = paths
        rank(FileSearch(query))
    }

    /// Keeps the strongest current-search candidates dominant while reserving room for
    /// semantic-only recall in the fixed-size d1 reranking prompt.
    private static func preliminaryCandidates(
        current: [CatalogFile],
        files: [CatalogFile],
        semanticScores: [String: Double],
        limit: Int
    ) -> [CatalogFile] {
        guard limit > 1, !semanticScores.isEmpty else { return Array(current.prefix(max(0, limit))) }
        let currentIDs = Set(current.map(\.id))
        let semanticRanked = files.compactMap { file -> (file: CatalogFile, similarity: Double)? in
            guard !currentIDs.contains(file.id), let similarity = semanticScores[file.id] else { return nil }
            return (file, similarity)
        }.sorted {
            if $0.similarity != $1.similarity { return $0.similarity > $1.similarity }
            if $0.file.modified != $1.file.modified { return $0.file.modified > $1.file.modified }
            return $0.file.id < $1.file.id
        }.map(\.file)
        let reserved = min(2, semanticRanked.count, max(0, limit - 1))
        var merged = Array(current.prefix(max(0, limit - reserved)))
        merged.append(contentsOf: semanticRanked.prefix(reserved))
        let mergedIDs = Set(merged.map(\.id))
        for file in current + semanticRanked where merged.count < limit && !mergedIDs.contains(file.id) {
            merged.append(file)
        }
        return merged
    }

    private func rank(_ request: FileSearch) {
        work?.cancel()
        work = Task { [weak self, catalog, generation, intent, rerankScores, semanticScores, spotlightHits] in
            let files = await catalog.snapshot()
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) {
                request.results(
                    in: files,
                    contentHits: spotlightHits,
                    intent: intent,
                    rerankScores: rerankScores,
                    semanticScores: semanticScores
                )
            }
            let matches = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            if self.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let attention = files
                    .filter { self.activeAttentionObligation(for: $0) != nil }
                    .sorted { $0.modified > $1.modified }
                let pinned = Array(attention.prefix(5))
                let pinnedIDs = Set(pinned.map(\.id))
                let rest = Array(matches.filter { !pinnedIDs.contains($0.id) }.prefix(35))
                self.attentionFiles = pinned
                self.recentFiles = rest
                self.results = pinned + rest
            } else {
                self.attentionFiles = []
                self.recentFiles = []
                if (self.navigating || self.previewing), let selected = self.selected,
                   !matches.contains(where: { $0.id == selected.id }), files.contains(where: { $0.id == selected.id }) {
                    self.results = [selected] + matches.prefix(39)
                } else {
                    self.results = matches
                }
            }
            if self.selected == nil { self.selection = self.results.first?.id }
            self.loading = self.metadata != nil && matches.isEmpty
        }
    }

    func move(_ delta: Int) {
        guard !loading, !results.isEmpty else { return }
        navigating = true
        let index = results.firstIndex { $0.id == selection } ?? 0
        selection = results[max(0, min(results.count - 1, index + delta))].id
    }

    func escape() {
        if previewing { previewing = false; navigating = false } else { dismiss() }
    }

    func preview() {
        if selected != nil { previewing.toggle() }
    }

    func open(reveal: Bool) {
        guard !loading, let selected else { return }
        guard FileManager.default.fileExists(atPath: selected.id) else {
            message = "This file is no longer available."
            return
        }
        if reveal {
            NSWorkspace.shared.activateFileViewerSelecting([selected.url])
        } else if !NSWorkspace.shared.open(selected.url) {
            message = "Couldn’t open this file. Try showing it in Finder."
            return
        }
        dismiss()
    }
}
