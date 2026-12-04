@preconcurrency import ApplicationServices
import Cocoa
import Foundation

struct HelperOptions: Sendable {
    var watchDir: String = (NSHomeDirectory() as NSString).appendingPathComponent("Downloads")
    var dmPath: String = "dm"
    var autoFilter: Bool = true
    var autoSearch: Bool = true
    var showMenuBar: Bool = false
    var fastOnly: Bool = false
    var checkOnly: Bool = false
    var statusOnly: Bool = false
    var requestAccessibilityOnly: Bool = false

    static func parse(_ args: [String]) -> HelperOptions {
        var opts = HelperOptions()
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--dir":
                if i + 1 < args.count { opts.watchDir = args[i + 1]; i += 1 }
            case "--dm":
                if i + 1 < args.count { opts.dmPath = args[i + 1]; i += 1 }
            case "--auto-filter":
                opts.autoFilter = true
            case "--no-auto-filter":
                opts.autoFilter = false
            case "--auto-search":
                opts.autoSearch = true
            case "--no-auto-search":
                opts.autoSearch = false
            case "--menubar":
                opts.showMenuBar = true
            case "--no-menubar":
                opts.showMenuBar = false
            case "--fast-only":
                opts.fastOnly = true
            case "--check-only":
                opts.checkOnly = true
            case "--status":
                opts.statusOnly = true
            case "--request-accessibility":
                opts.requestAccessibilityOnly = true
            default:
                break
            }
            i += 1
        }
        return opts
    }
}

struct ClickContext: Sendable {
    let timestamp: Date
    let appName: String
    let windowTitle: String
    let pageURL: String
    let buttonLabel: String
    let nearbyText: String
}

struct MatchedFile: Decodable, Sendable {
    let path: String
    let name: String
    let tags: [String]
}

struct UploadPrediction: Decodable, Sendable {
    let folder_ids: [String]
    let tags: [String]
    let confidence: Double
    let source: String
    let matched_files: [MatchedFile]
}

struct StatusReport: Encodable, Sendable {
    let accessibility_trusted: Bool
    let bundle_id: String
    let executable: String
}

private let browserHints: [String] = [
    "chrome",
    "arc",
    "brave",
    "edge",
    "safari",
    "firefox",
    "opera",
    "zen",
    "dia",
    "vivaldi",
    "chromium",
]

// MARK: - Accessibility Helpers

private func openAccessibilitySettingsPane() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
        NSWorkspace.shared.open(url)
    }
}

private func promptForAccessibilityTrust() -> Bool {
    let promptKey = "AXTrustedCheckOptionPrompt"
    let opts = [promptKey: true] as CFDictionary
    return AXIsProcessTrustedWithOptions(opts)
}

private func printStatusJSON(trusted: Bool) {
    let report = StatusReport(
        accessibility_trusted: trusted,
        bundle_id: Bundle.main.bundleIdentifier ?? "",
        executable: CommandLine.arguments.first ?? ""
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) {
        print(text)
    }
}

private func axAttributeString(_ element: AXUIElement, _ attribute: String) -> String? {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard err == .success, let value else { return nil }
    if let s = value as? String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    if let url = value as? URL {
        let s = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
    return nil
}

private func axAttributeElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard err == .success, let value else { return nil }
    guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return unsafeBitCast(value, to: AXUIElement.self)
}

private func axAttributeChildren(_ element: AXUIElement, _ attribute: String = kAXChildrenAttribute) -> [AXUIElement] {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard err == .success, let arr = value as? [AnyObject] else { return [] }
    return arr.compactMap { item in
        CFGetTypeID(item) == AXUIElementGetTypeID() ? unsafeBitCast(item, to: AXUIElement.self) : nil
    }
}

private func axFrame(_ element: AXUIElement) -> CGRect? {
    var posVal: CFTypeRef?
    var sizeVal: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
          AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
          let posVal, let sizeVal else { return nil }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(unsafeBitCast(posVal, to: AXValue.self), .cgPoint, &pt),
          AXValueGetValue(unsafeBitCast(sizeVal, to: AXValue.self), .cgSize, &sz) else {
        return nil
    }
    return CGRect(origin: pt, size: sz)
}

private func axLabel(for element: AXUIElement) -> String? {
    for attr in [
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXHelpAttribute,
        "AXPlaceholderValue",
    ] {
        if let text = axAttributeString(element, attr) {
            return text
        }
    }
    return nil
}

private func collectTree(_ root: AXUIElement, maxDepth: Int = 8, maxNodes: Int = 280) -> [AXUIElement] {
    var queue: [(AXUIElement, Int)] = [(root, 0)]
    var result: [AXUIElement] = []
    var idx = 0
    while idx < queue.count, result.count < maxNodes {
        let (node, depth) = queue[idx]
        idx += 1
        result.append(node)
        if depth < maxDepth {
            for child in axAttributeChildren(node) {
                queue.append((child, depth + 1))
            }
        }
    }
    return result
}

private func enableBrowserAccessibilityIfNeeded(_ app: NSRunningApplication, appElement: AXUIElement) {
    let lowerName = (app.localizedName ?? "").lowercased()
    let lowerBundle = (app.bundleIdentifier ?? "").lowercased()
    if browserHints.contains(where: { lowerName.contains($0) || lowerBundle.contains($0) }) {
        _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }
}

private func extractBrowserURL(from appElement: AXUIElement, hitElement: AXUIElement?) -> String {
    // 1. Walk up from clicked element to find AXWebArea -> AXURL
    var current = hitElement
    for _ in 0..<8 {
        guard let el = current else { break }
        let role = axAttributeString(el, kAXRoleAttribute) ?? ""
        if role == "AXWebArea", let urlStr = axAttributeString(el, "AXURL") {
            return urlStr
        }
        current = axAttributeElement(el, kAXParentAttribute)
    }

    // 2. Inspect focused window for AXWebArea AXURL or address bar AXTextField
    guard let win = axAttributeElement(appElement, kAXFocusedWindowAttribute) else {
        return ""
    }
    for node in collectTree(win, maxDepth: 6, maxNodes: 160) {
        let role = axAttributeString(node, kAXRoleAttribute) ?? ""
        if role == "AXWebArea", let urlStr = axAttributeString(node, "AXURL") {
            return urlStr
        }
        if role == kAXTextFieldRole || role == kAXComboBoxRole {
            let desc = (axAttributeString(node, kAXDescriptionAttribute) ?? "").lowercased()
            let ident = (axAttributeString(node, "AXIdentifier") ?? "").lowercased()
            if desc.contains("address") || desc.contains("url") || ident.contains("address") {
                if let val = axAttributeString(node, kAXValueAttribute) {
                    return val
                }
            }
        }
    }
    return ""
}

private func findOpenPanelInApp(_ app: NSRunningApplication) -> (panel: AXUIElement, appElement: AXUIElement)? {
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    var roots: [AXUIElement] = []
    if let focused = axAttributeElement(appEl, kAXFocusedWindowAttribute) {
        roots.append(focused)
    }
    roots.append(contentsOf: axAttributeChildren(appEl, kAXWindowsAttribute))

    for root in roots {
        let candidates = [root] + axAttributeChildren(root)
        for cand in candidates {
            let role = axAttributeString(cand, kAXRoleAttribute) ?? ""
            guard role == kAXSheetRole || role == "AXDialog" || role == kAXWindowRole else {
                continue
            }
            let subrole = axAttributeString(cand, kAXSubroleAttribute) ?? ""
            let title = (axAttributeString(cand, kAXTitleAttribute) ?? "").lowercased()
            let nodes = collectTree(cand, maxDepth: 6, maxNodes: 180)
            var hasOutline = false
            var hasOpenOrUploadButton = false
            for node in nodes {
                let nRole = axAttributeString(node, kAXRoleAttribute) ?? ""
                if nRole == kAXOutlineRole {
                    hasOutline = true
                } else if nRole == kAXButtonRole {
                    let btnTitle = (axAttributeString(node, kAXTitleAttribute) ?? "").lowercased()
                    if ["open", "upload", "choose", "select", "attach"].contains(btnTitle) {
                        hasOpenOrUploadButton = true
                    }
                }
                if hasOutline && hasOpenOrUploadButton {
                    return (cand, appEl)
                }
            }
            if (subrole == kAXDialogSubrole || title == "open") && hasOutline {
                return (cand, appEl)
            }
        }
    }
    return nil
}

private func findOpenPanel(frontmost app: NSRunningApplication) -> (panel: AXUIElement, appElement: AXUIElement)? {
    if let direct = findOpenPanelInApp(app) {
        return direct
    }
    // Sandboxed macOS apps (e.g. Safari) can host NSOpenPanel in openAndSavePanelService XPC
    for running in NSWorkspace.shared.runningApplications {
        let bid = (running.bundleIdentifier ?? "").lowercased()
        if bid.contains("openandsavepanelservice") {
            if let xpcPanel = findOpenPanelInApp(running) {
                return xpcPanel
            }
        }
    }
    return nil
}

private func captureClickContext(at screenPoint: CGPoint) -> ClickContext? {
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    let appName = app.localizedName ?? ""
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    enableBrowserAccessibilityIfNeeded(app, appElement: appEl)

    let windowTitle = axAttributeElement(appEl, kAXFocusedWindowAttribute)
        .flatMap { axAttributeString($0, kAXTitleAttribute) } ?? ""

    // Convert Cocoa bottom-left screen coordinates to Quartz top-left coordinates
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    let axPoint = CGPoint(x: screenPoint.x, y: primaryHeight - screenPoint.y)

    var hit: AXUIElement?
    var buttonLabel = ""
    var nearbyText = ""

    if AXUIElementCopyElementAtPosition(appEl, Float(axPoint.x), Float(axPoint.y), &hit) == .success,
       let hit {
        buttonLabel = axLabel(for: hit) ?? ""
        var current: AXUIElement? = hit
        for _ in 0..<4 {
            guard let el = current else { break }
            if buttonLabel.isEmpty, let lbl = axLabel(for: el) {
                buttonLabel = lbl
            }
            if let parent = axAttributeElement(el, kAXParentAttribute) {
                if nearbyText.isEmpty {
                    let siblingTexts = axAttributeChildren(parent)
                        .prefix(6)
                        .compactMap { axLabel(for: $0) }
                    if !siblingTexts.isEmpty {
                        nearbyText = siblingTexts.joined(separator: " ")
                    }
                }
                current = parent
            } else {
                break
            }
        }
    }

    let pageURL = extractBrowserURL(from: appEl, hitElement: hit)

    return ClickContext(
        timestamp: Date(),
        appName: appName,
        windowTitle: windowTitle,
        pageURL: pageURL,
        buttonLabel: buttonLabel,
        nearbyText: nearbyText
    )
}

@discardableResult
private func selectSidebarLabel(in panel: AXUIElement, candidateLabels: [String]) -> Bool {
    let targets = candidateLabels.flatMap { ["Downloads - \($0)", $0] }
    let nodes = collectTree(panel, maxDepth: 9, maxNodes: 380)
    for node in nodes {
        let role = axAttributeString(node, kAXRoleAttribute) ?? ""
        guard role == kAXRowRole || role == kAXCellRole || role == kAXStaticTextRole || role == kAXTextFieldRole else {
            continue
        }
        let text = axLabel(for: node) ?? ""
        if targets.contains(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) {
            var targetRow: AXUIElement = node
            if role != kAXRowRole {
                var cur: AXUIElement? = node
                for _ in 0..<3 {
                    if let parent = cur.flatMap({ axAttributeElement($0, kAXParentAttribute) }) {
                        if (axAttributeString(parent, kAXRoleAttribute) ?? "") == kAXRowRole {
                            targetRow = parent
                            break
                        }
                        cur = parent
                    } else {
                        break
                    }
                }
            }
            if AXUIElementSetAttributeValue(targetRow, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
                AXUIElementPerformAction(targetRow, kAXPressAction as CFString)
                return true
            }
            if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success {
                return true
            }
        }
    }
    return false
}

private func postReturnKey() {
    let src = CGEventSource(stateID: .hidSystemState)
    let keyReturn: CGKeyCode = 36
    if let down = CGEvent(keyboardEventSource: src, virtualKey: keyReturn, keyDown: true),
       let up = CGEvent(keyboardEventSource: src, virtualKey: keyReturn, keyDown: false) {
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

@discardableResult
private func populateSearchField(in panel: AXUIElement, tag: String) -> Bool {
    let nodes = collectTree(panel, maxDepth: 7, maxNodes: 260)
    for node in nodes {
        let role = axAttributeString(node, kAXRoleAttribute) ?? ""
        let subrole = axAttributeString(node, kAXSubroleAttribute) ?? ""
        if subrole == kAXSearchFieldSubrole || (role == kAXTextFieldRole && subrole.lowercased().contains("search")) {
            _ = AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            let query = "tag:\(tag)" as CFTypeRef
            if AXUIElementSetAttributeValue(node, kAXValueAttribute as CFString, query) == .success {
                _ = AXUIElementPerformAction(node, kAXConfirmAction as CFString)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                    postReturnKey()
                }
                return true
            }
        }
    }
    return false
}

private func navigatePanelToFile(_ path: String) {
    let pasteboard = NSPasteboard.general
    let previousClipboard = pasteboard.string(forType: .string)
    pasteboard.clearContents()
    pasteboard.setString(path, forType: .string)

    let src = CGEventSource(stateID: .hidSystemState)
    let keyG: CGKeyCode = 5
    let keyV: CGKeyCode = 9

    // Cmd+Shift+G
    if let down = CGEvent(keyboardEventSource: src, virtualKey: keyG, keyDown: true),
       let up = CGEvent(keyboardEventSource: src, virtualKey: keyG, keyDown: false) {
        down.flags = [.maskCommand, .maskShift]
        up.flags = [.maskCommand, .maskShift]
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
        // Cmd+V
        if let down = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: false) {
            down.flags = [.maskCommand]
            up.flags = [.maskCommand]
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            postReturnKey()
            // Restore previous clipboard after Go to Folder completes
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if let previousClipboard {
                    pasteboard.clearContents()
                    pasteboard.setString(previousClipboard, forType: .string)
                }
            }
        }
    }
}

// MARK: - Floating Shelf Panel

@MainActor
final class FloatingShelfController {
    private let panel: NSPanel
    private let headerLabel = NSTextField(labelWithString: "")
    private let filterButton = NSButton(title: "", target: nil, action: nil)
    private let filesStack = NSStackView()
    private var currentFiles: [MatchedFile] = []
    private var primaryTag: String?
    var onFilterRequested: ((String) -> Void)?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 156),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]

        let visual = NSVisualEffectView(frame: panel.contentRect(forFrameRect: panel.frame))
        visual.material = .popover
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 12
        visual.layer?.borderWidth = 1
        visual.layer?.borderColor = NSColor.separatorColor.cgColor

        headerLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        headerLabel.textColor = .labelColor

        filterButton.bezelStyle = .rounded
        filterButton.controlSize = .small
        filterButton.font = .systemFont(ofSize: 11)
        filterButton.target = self
        filterButton.action = #selector(didClickFilterTag(_:))
        filterButton.isHidden = true

        let headerRow = NSStackView(views: [headerLabel, filterButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8

        filesStack.orientation = .vertical
        filesStack.alignment = .leading
        filesStack.spacing = 4

        let container = NSStackView(views: [headerRow, filesStack])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 8
        container.translatesAutoresizingMaskIntoConstraints = false

        visual.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: visual.topAnchor, constant: 10),
            container.leadingAnchor.constraint(equalTo: visual.leadingAnchor, constant: 12),
            container.trailingAnchor.constraint(equalTo: visual.trailingAnchor, constant: -12),
            container.bottomAnchor.constraint(equalTo: visual.bottomAnchor, constant: -10),
        ])
        panel.contentView = visual
    }

    func show(prediction: UploadPrediction, anchorFrame: CGRect?) {
        let tagText = prediction.tags.isEmpty ? "No exact label match" : prediction.tags.joined(separator: " • ")
        headerLabel.stringValue = "Suggested: \(tagText)"
        primaryTag = prediction.tags.first
        if let first = primaryTag {
            filterButton.title = "Filter: tag:\(first)"
            filterButton.isHidden = false
        } else {
            filterButton.isHidden = true
        }

        for view in filesStack.arrangedSubviews {
            filesStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        currentFiles = Array(prediction.matched_files.prefix(5))

        if currentFiles.isEmpty {
            let emptyLbl = NSTextField(labelWithString: "No matching files found in watched folder.")
            emptyLbl.font = .systemFont(ofSize: 11)
            emptyLbl.textColor = .secondaryLabelColor
            filesStack.addArrangedSubview(emptyLbl)
        } else {
            for (idx, file) in currentFiles.enumerated() {
                let btn = NSButton(title: "\(file.name)  [\(file.tags.joined(separator: ", "))]", target: self, action: #selector(didClickFile(_:)))
                btn.tag = idx
                btn.bezelStyle = .recessed
                btn.isBordered = true
                btn.font = .systemFont(ofSize: 11.5)
                filesStack.addArrangedSubview(btn)
            }
        }

        let targetHeight = CGFloat(50 + max(1, currentFiles.count) * 26)
        var origin = CGPoint(x: 200, y: 500)
        if let anchorFrame, let primaryHeight = NSScreen.screens.first?.frame.height {
            let cocoaTop = primaryHeight - anchorFrame.minY
            origin = CGPoint(x: anchorFrame.minX, y: cocoaTop + 8)
        }
        panel.setFrame(NSRect(x: origin.x, y: origin.y, width: 480, height: targetHeight), display: true)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }

    @objc private func didClickFile(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < currentFiles.count else { return }
        let filePath = currentFiles[idx].path
        hide()
        navigatePanelToFile(filePath)
    }

    @objc private func didClickFilterTag(_ sender: NSButton) {
        guard let tag = primaryTag else { return }
        onFilterRequested?(tag)
    }
}

// MARK: - Menubar Controller & App Entrypoint

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options: HelperOptions
    private var statusItem: NSStatusItem?
    private let shelf = FloatingShelfController()
    private var lastClick: ClickContext?
    private var handledPanelHash: Int?
    private var activePanel: AXUIElement?
    private var pollTimer: Timer?
    private var lastKnownTrusted: Bool = false
    private var lastPredictionSummary: String = "Waiting for upload dialog…"

    init(options: HelperOptions) {
        self.options = options
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        lastKnownTrusted = AXIsProcessTrusted()
        if options.showMenuBar {
            setupMenuBar()
        }

        shelf.onFilterRequested = { [weak self] tag in
            guard let self, let panel = self.activePanel else { return }
            if !selectSidebarLabel(in: panel, candidateLabels: [tag]) {
                _ = populateSearchField(in: panel, tag: tag)
            }
        }

        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            let loc = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self, AXIsProcessTrusted() else { return }
                if let ctx = captureClickContext(at: loc) {
                    self.lastClick = ctx
                }
            }
        }

        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = lastKnownTrusted ? "DM Tags" : "DM Tags (!)"
        statusItem = item
        rebuildMenu()
    }

    private func rebuildMenu() {
        guard options.showMenuBar, statusItem != nil else { return }
        let menu = NSMenu()
        let trusted = AXIsProcessTrusted()
        statusItem?.button?.title = trusted ? "DM Tags" : "DM Tags (!)"
        menu.addItem(withTitle: "Accessibility: \(trusted ? "Granted" : "Not Granted")", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "Watching: \(options.watchDir)", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: lastPredictionSummary, action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        if !trusted {
            let grantItem = NSMenuItem(title: "Request Accessibility Permission…", action: #selector(requestAccessibility), keyEquivalent: "")
            grantItem.target = self
            menu.addItem(grantItem)
        }
        let openSettingsItem = NSMenuItem(title: "Open Accessibility Settings…", action: #selector(openSettings), keyEquivalent: "")
        openSettingsItem.target = self
        menu.addItem(openSettingsItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Upload Picker Helper", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem?.menu = menu
    }

    @objc private func requestAccessibility() {
        _ = promptForAccessibilityTrust()
        openAccessibilitySettingsPane()
        rebuildMenu()
    }

    @objc private func openSettings() {
        openAccessibilitySettingsPane()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func tick() {
        let trusted = AXIsProcessTrusted()
        if trusted != lastKnownTrusted {
            lastKnownTrusted = trusted
            rebuildMenu()
        }
        guard trusted else { return }
        checkForOpenPanel()
    }

    private func checkForOpenPanel() {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return
        }
        if front.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return
        }
        guard let found = findOpenPanel(frontmost: front) else {
            if handledPanelHash != nil {
                handledPanelHash = nil
                activePanel = nil
                shelf.hide()
            }
            return
        }

        let panelHash = Int(CFHash(found.panel))
        guard handledPanelHash != panelHash else { return }
        handledPanelHash = panelHash
        activePanel = found.panel

        let frame = axFrame(found.panel)
        let recentClick: ClickContext
        if let click = lastClick, Date().timeIntervalSince(click.timestamp) <= 4.0 {
            recentClick = click
        } else {
            let frontEl = AXUIElementCreateApplication(front.processIdentifier)
            let winTitle = axAttributeElement(frontEl, kAXFocusedWindowAttribute)
                .flatMap { axAttributeString($0, kAXTitleAttribute) } ?? ""
            let urlStr = extractBrowserURL(from: frontEl, hitElement: nil)
            recentClick = ClickContext(
                timestamp: Date(),
                appName: front.localizedName ?? "",
                windowTitle: winTitle,
                pageURL: urlStr,
                buttonLabel: "",
                nearbyText: ""
            )
        }

        runPrediction(for: recentClick, expectedPanelHash: panelHash, panelFrame: frame)
    }

    private func runPrediction(for ctx: ClickContext, expectedPanelHash: Int, panelFrame: CGRect?) {
        let dmPath = options.dmPath
        let watchDir = options.watchDir
        let fastOnly = options.fastOnly
        let autoFilter = options.autoFilter
        let autoSearch = options.autoSearch

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: dmPath)
            var args = [
                "predict-upload",
                "--dir", watchDir,
                "--button", ctx.buttonLabel,
                "--window", ctx.windowTitle,
                "--url", ctx.pageURL,
                "--app", ctx.appName,
                "--nearby", ctx.nearbyText,
                "--json",
            ]
            if fastOnly {
                args.append("--fast-only")
            }
            proc.arguments = args

            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = Pipe()

            var decoded: UploadPrediction?
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    decoded = try? JSONDecoder().decode(UploadPrediction.self, from: data)
                }
            } catch {
                decoded = nil
            }

            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.handledPanelHash == expectedPanelHash,
                      let panel = self.activePanel,
                      let prediction = decoded else { return }
                self.lastPredictionSummary = "Last: \(prediction.tags.joined(separator: ", ")) (\(prediction.source))"
                self.rebuildMenu()

                if autoFilter, !prediction.tags.isEmpty {
                    let selected = selectSidebarLabel(in: panel, candidateLabels: prediction.tags)
                    if !selected, autoSearch, let firstTag = prediction.tags.first {
                        _ = populateSearchField(in: panel, tag: firstTag)
                    }
                }
                self.shelf.show(prediction: prediction, anchorFrame: panelFrame)
            }
        }
    }
}

@main
struct UploadPickerHelperMain {
    static func main() {
        let opts = HelperOptions.parse(CommandLine.arguments)
        if opts.checkOnly {
            print("ok")
            return
        }
        if opts.statusOnly {
            printStatusJSON(trusted: AXIsProcessTrusted())
            return
        }
        if opts.requestAccessibilityOnly {
            let trusted = promptForAccessibilityTrust()
            if !trusted {
                openAccessibilitySettingsPane()
            }
            printStatusJSON(trusted: trusted)
            return
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate(options: opts)
            app.delegate = delegate
            app.run()
        }
    }
}
