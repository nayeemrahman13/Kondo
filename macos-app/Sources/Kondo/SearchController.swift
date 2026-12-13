import AppKit
import Carbon.HIToolbox
import KondoCore
import SwiftUI

private final class SearchPanel: NSPanel {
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
        registered = RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey),
            EventHotKeyID(signature: 0x4B4E444F, id: 1), GetApplicationEventTarget(), 0, &hotKey) == noErr
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(!value, forKey: "disableSearchShortcut")
        if value { start() } else { stop() }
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
        let model = SearchModel(catalog: state.catalog, config: state.config, engine: state.isModelReady ? state.engine : nil)
        model.dismiss = { [weak self] in self?.dismiss() }
        let window = SearchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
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
    var root: URL { config.watchDirectoryURL }
    private var semanticWork: Task<Void, Never>?
    private var intent: DocumentIntent?
    private var spotlightHits = Set<String>()
    var refining = false
    var query = "" { didSet { refresh() } }
    var results: [CatalogFile] = []
    var selection: String?
    var previewing = false
    var navigating = false
    var loading = true
    var message: String?
    var dismiss: () -> Void = {}
    private var work: Task<Void, Never>?
    private var spotlightWork: Task<Void, Never>?
    private var metadata: NSMetadataQuery?
    private var generation = 0

    init(catalog: FileCatalog, config: KondoConfig, engine: (any DecisionEngine)?) {
        self.catalog = catalog
        self.config = config
        self.engine = engine
    }

    var selected: CatalogFile? { results.first { $0.id == selection } }

    func stop() {
        generation += 1
        work?.cancel()
        spotlightWork?.cancel()
        semanticWork?.cancel()
        intent = nil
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
        guard let engine, request.terms.count >= 2 else { return }
        semanticWork = Task { [weak self, catalog, config, generation, query] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard await catalog.snapshot().contains(where: { $0.profile != nil }),
                  !Task.isCancelled, self?.generation == generation else { return }
            self?.refining = true
            let suggestion = await DocumentIntent.interpret(query, config: config, engine: engine)
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            self.refining = false
            self.intent = suggestion
            if suggestion != nil { self.rank(request) }
        }
    }

    private func searchContent(_ request: FileSearch) {
        let search = NSMetadataQuery()
        search.searchScopes = [root.path]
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

    private func rank(_ request: FileSearch) {
        work?.cancel()
        work = Task { [weak self, catalog, generation, intent, spotlightHits] in
            let files = await catalog.snapshot()
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) { request.results(in: files, contentHits: spotlightHits, intent: intent) }
            let matches = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            if (self.navigating || self.previewing), let selected = self.selected,
               !matches.contains(where: { $0.id == selected.id }), files.contains(where: { $0.id == selected.id }) {
                self.results = [selected] + matches.prefix(39)
            } else {
                self.results = matches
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
