@preconcurrency import ApplicationServices
import Cocoa
import Foundation
import KondoCore
import OSLog
import SwiftUI

private struct ClickSnapshot: Sendable {
    let pid: pid_t
    let timestamp: Date
    let appName: String
    let windowTitle: String
    let pageURL: String
    let buttonLabel: String
    let nearbyText: String
    let hitFrame: CGRect?
    let sectionFrame: CGRect?
    let clickedIsMenu: Bool
}

private struct ConversationCaptureResult: Sendable {
    let text: String
    let snippetCount: Int
    let containerSize: CGSize?
}

private enum AppliedFilterMode {
    case sidebar
    case searchField

    var logName: String {
        switch self {
        case .sidebar: "sidebar"
        case .searchField: "searchField"
        }
    }
}

private let browserHints: [String] = [
    "chrome", "arc", "brave", "edge", "safari", "firefox",
    "opera", "zen", "dia", "vivaldi", "chromium", "aside",
]

private let electronAppHints: [String] = [
    "slack", "discord", "teams", "notion", "claude", "chatgpt",
    "linear", "visual studio code", "vscode", "figma", "whatsapp",
    "obsidian", "cursor", "electron",
]

// MARK: - Accessibility Utilities

enum AccessibilityTools {
    static func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Only call when the user explicitly clicks the permission button in Onboarding or Settings.
    @discardableResult
    static func requestPermissionAndOpenSettings() -> Bool {
        let promptKey = "AXTrustedCheckOptionPrompt"
        let opts = [promptKey: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)
        if !trusted {
            openAccessibilitySettingsPane()
        }
        return trusted
    }

    static func openAccessibilitySettingsPane() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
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

private func axAttributeBool(_ element: AXUIElement, _ attribute: String) -> Bool {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard err == .success, let value else { return false }
    if let b = value as? Bool { return b }
    if let n = value as? NSNumber { return n.boolValue }
    return false
}

private func axAttributeElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard err == .success, let value else { return nil }
    guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return unsafeDowncast(value, to: AXUIElement.self)
}

private func axAttributeChildren(_ element: AXUIElement, _ attribute: String = kAXChildrenAttribute) -> [AXUIElement] {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard err == .success, let arr = value as? [AnyObject] else { return [] }
    return arr.compactMap { item in
        CFGetTypeID(item) == AXUIElementGetTypeID() ? unsafeDowncast(item, to: AXUIElement.self) : nil
    }
}

private func axFrame(_ element: AXUIElement) -> CGRect? {
    var posVal: CFTypeRef?
    var sizeVal: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
          AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
          let posVal, let sizeVal,
          CFGetTypeID(posVal) == AXValueGetTypeID(),
          CFGetTypeID(sizeVal) == AXValueGetTypeID() else { return nil }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(unsafeDowncast(posVal, to: AXValue.self), .cgPoint, &pt),
          AXValueGetValue(unsafeDowncast(sizeVal, to: AXValue.self), .cgSize, &sz) else {
        return nil
    }
    guard pt.x.isFinite, pt.y.isFinite, sz.width.isFinite, sz.height.isFinite,
          sz.width >= 0, sz.height >= 0 else { return nil }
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

private func isBrowserApp(_ app: NSRunningApplication) -> Bool {
    let lowerName = (app.localizedName ?? "").lowercased()
    let lowerBundle = (app.bundleIdentifier ?? "").lowercased()
    return browserHints.contains(where: { lowerName.contains($0) || lowerBundle.contains($0) })
}

private func isElectronOrWebViewApp(_ app: NSRunningApplication) -> Bool {
    let lowerName = (app.localizedName ?? "").lowercased()
    let lowerBundle = (app.bundleIdentifier ?? "").lowercased()
    return electronAppHints.contains(where: { lowerName.contains($0) || lowerBundle.contains($0) })
}

private func enableAppAccessibilityIfNeeded(_ app: NSRunningApplication, appElement: AXUIElement) {
    if isBrowserApp(app) {
        _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }
    if isElectronOrWebViewApp(app) {
        _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }
}

private func nonPanelWindow(for appElement: AXUIElement, excluding activePanel: AXUIElement) -> AXUIElement? {
    if let focused = axAttributeElement(appElement, kAXFocusedWindowAttribute),
       !CFEqual(focused, activePanel),
       !isLikelyOpenPanel(focused, isXPCService: false) {
        return focused
    }
    var fallback: AXUIElement?
    for win in axAttributeChildren(appElement, kAXWindowsAttribute) {
        if CFEqual(win, activePanel) || isLikelyOpenPanel(win, isXPCService: false) {
            continue
        }
        let subrole = axAttributeString(win, kAXSubroleAttribute) ?? ""
        if subrole == kAXStandardWindowSubrole {
            return win
        }
        if fallback == nil {
            fallback = win
        }
    }
    return fallback
}

private func extractBrowserURL(
    from appElement: AXUIElement,
    hitElement: AXUIElement?,
    preferredWindow: AXUIElement? = nil
) -> String {
    var current = hitElement
    for _ in 0..<8 {
        guard let el = current else { break }
        let role = axAttributeString(el, kAXRoleAttribute) ?? ""
        if role == "AXWebArea", let urlStr = axAttributeString(el, "AXURL") {
            return urlStr
        }
        current = axAttributeElement(el, kAXParentAttribute)
    }

    guard let win = preferredWindow ?? axAttributeElement(appElement, kAXFocusedWindowAttribute) else {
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

/// Strictly distinguishes genuine macOS NSOpenPanel dialogs from ordinary app windows (IDEs, Finder, browsers).
private func isLikelyOpenPanel(_ cand: AXUIElement, isXPCService: Bool) -> Bool {
    let role = axAttributeString(cand, kAXRoleAttribute) ?? ""
    let subrole = axAttributeString(cand, kAXSubroleAttribute) ?? ""
    let isSheetOrDialog = role == kAXSheetRole
        || role == "AXDialog"
        || subrole == kAXDialogSubrole
        || subrole == "AXSystemDialog"
    guard isSheetOrDialog || isXPCService else {
        return false
    }

    if axAttributeBool(cand, kAXMinimizedAttribute) {
        return false
    }
    guard let frame = axFrame(cand), frame.width >= 240, frame.height >= 180 else {
        return false
    }

    let nodes = collectTree(cand, maxDepth: 7, maxNodes: 220)
    var hasFileList = false
    var hasCancelButton = false
    var hasConfirmButton = false
    var hasPanelMarker = isXPCService

    for node in nodes {
        let nRole = axAttributeString(node, kAXRoleAttribute) ?? ""
        let nSubrole = axAttributeString(node, kAXSubroleAttribute) ?? ""
        let nIdent = (axAttributeString(node, "AXIdentifier") ?? "").lowercased()

        if nRole == kAXOutlineRole || nRole == kAXBrowserRole {
            hasFileList = true
        } else if nRole == kAXButtonRole {
            let btnTitle = (axAttributeString(node, kAXTitleAttribute) ?? "").lowercased()
            if btnTitle == "cancel" {
                hasCancelButton = true
            } else if ["open", "upload", "choose", "select", "attach"].contains(btnTitle) {
                hasConfirmButton = true
            }
        }

        if nSubrole == kAXSearchFieldSubrole
            || nRole == kAXPopUpButtonRole
            || nIdent.contains("nsnav")
            || nIdent.contains("open-panel")
            || nIdent.contains("sidebar") {
            hasPanelMarker = true
        }

        if hasFileList && hasCancelButton && hasConfirmButton && hasPanelMarker {
            return true
        }
    }

    return false
}

private func findOpenPanelInApp(
    _ app: NSRunningApplication,
    isXPCService: Bool
) -> (panel: AXUIElement, appElement: AXUIElement)? {
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    var roots: [AXUIElement] = []
    if let focused = axAttributeElement(appEl, kAXFocusedWindowAttribute) {
        roots.append(focused)
    }


    for root in roots {
        let candidates = [root] + axAttributeChildren(root)
        for cand in candidates {
            if isLikelyOpenPanel(cand, isXPCService: isXPCService) {
                return (cand, appEl)
            }
        }
    }
    return nil
}

private func findOpenPanel(
    frontmost app: NSRunningApplication,
    allowXPCFallback: Bool
) -> (panel: AXUIElement, appElement: AXUIElement)? {
    if let direct = findOpenPanelInApp(app, isXPCService: false) {
        return direct
    }
    guard allowXPCFallback else { return nil }
    for running in NSWorkspace.shared.runningApplications {
        let bid = (running.bundleIdentifier ?? "").lowercased()
        if bid.contains("openandsavepanelservice"), axAttributeBool(AXUIElementCreateApplication(running.processIdentifier), kAXFrontmostAttribute) {
            if let xpcPanel = findOpenPanelInApp(running, isXPCService: true) {
                return xpcPanel
            }
        }
    }
    return nil
}

private func captureClickSnapshot(at screenPoint: CGPoint) -> (snapshot: ClickSnapshot, hitElement: AXUIElement?)? {
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    let appName = app.localizedName ?? ""
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    enableAppAccessibilityIfNeeded(app, appElement: appEl)

    let windowTitle = axAttributeElement(appEl, kAXFocusedWindowAttribute)
        .flatMap { axAttributeString($0, kAXTitleAttribute) } ?? ""

    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    let axPoint = CGPoint(x: screenPoint.x, y: primaryHeight - screenPoint.y)

    var hit: AXUIElement?
    var clickedControl: AXUIElement?
    var buttonLabel = ""
    var nearbyText = ""
    var hitFrame: CGRect?
    var sectionFrame: CGRect?
    var clickedIsMenu = false

    if AXUIElementCopyElementAtPosition(appEl, Float(axPoint.x), Float(axPoint.y), &hit) == .success,
       let hit {
        let interactiveRoles: Set<String> = [kAXButtonRole, "AXMenuItem", "AXLink", "AXPopUpButton"]
        clickedControl = hit


        // Walk up up to 3 hops to locate the nearest interactive control if the click hit an icon/span inside a button.
        var probe: AXUIElement? = hit
        for _ in 0..<3 {
            guard let el = probe else { break }
            let role = axAttributeString(el, kAXRoleAttribute) ?? ""
            if interactiveRoles.contains(role) {
                clickedControl = el
                buttonLabel = axAttributeString(el, kAXTitleAttribute)
                    ?? axAttributeString(el, kAXDescriptionAttribute) ?? ""
                break
            }

            guard let parent = axAttributeElement(el, kAXParentAttribute) else { break }
            let pRole = axAttributeString(parent, kAXRoleAttribute) ?? ""
            if pRole == "AXWebArea" || pRole == kAXWindowRole || pRole == kAXApplicationRole {
                break
            }
            probe = parent
        }

        let controlAnchor = clickedControl ?? hit
        let controlRole = axAttributeString(controlAnchor, kAXRoleAttribute) ?? ""
        if controlRole == "AXMenuItem" || controlRole == "AXMenu" {
            clickedIsMenu = true
        }
        hitFrame = axFrame(controlAnchor)

        var sectionContainer: AXUIElement? = controlAnchor
        var current: AXUIElement? = controlAnchor
        for depth in 0..<4 {
            guard let el = current else { break }
            if let parent = axAttributeElement(el, kAXParentAttribute) {
                let pRole = axAttributeString(parent, kAXRoleAttribute) ?? ""
                if pRole == "AXWebArea" || pRole == kAXWindowRole || pRole == kAXApplicationRole {
                    break
                }
                if pRole == "AXMenu" || pRole == "AXPopover" {
                    clickedIsMenu = true
                }
                if depth >= 1 {
                    sectionContainer = parent
                    sectionFrame = axFrame(parent)
                    let candidateText = collectSectionText(from: parent, maxChars: 600)
                    if !candidateText.isEmpty {
                        nearbyText = candidateText
                    }
                    if candidateText.count >= 20 {
                        break
                    }
                }
                current = parent
            } else {
                break
            }
        }

        if let container = sectionContainer {
            let cRole = axAttributeString(container, kAXRoleAttribute) ?? ""
            if cRole == "AXMenu" || cRole == "AXPopover" {
                clickedIsMenu = true
            }
            if sectionFrame == nil {
                sectionFrame = axFrame(container)
            }
            if nearbyText.isEmpty {
                nearbyText = collectSectionText(from: container, maxChars: 600)
            }
        }
    }

    let pageURL = extractBrowserURL(from: appEl, hitElement: hit)
    let snapshot = ClickSnapshot(
        pid: app.processIdentifier,
        timestamp: Date(),
        appName: appName,
        windowTitle: windowTitle,
        pageURL: pageURL,
        buttonLabel: buttonLabel,
        nearbyText: nearbyText,
        hitFrame: hitFrame,
        sectionFrame: sectionFrame,
        clickedIsMenu: clickedIsMenu
    )
    return (snapshot, clickedControl ?? hit)
}

private func collectSectionText(from container: AXUIElement, maxChars: Int) -> String {
    let skipSubtreeRoles: Set<String> = [
        kAXButtonRole, "AXImage", "AXMenuItem", "AXPopUpButton", kAXSheetRole, "AXDialog",
    ]
    var queue: [(AXUIElement, Int)] = [(container, 0)]
    var idx = 0
    var visited = 0
    var seen = Set<String>()
    var parts: [String] = []
    var totalChars = 0

    while idx < queue.count, visited < 160 {
        let (node, depth) = queue[idx]
        idx += 1
        visited += 1

        let role = axAttributeString(node, kAXRoleAttribute) ?? ""
        if depth > 0, skipSubtreeRoles.contains(role) {
            continue
        }

        if role == kAXStaticTextRole || role == "AXHeading" {
            if let text = axLabel(for: node) {
                let normalized = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !normalized.isEmpty, normalized.count <= 240 {
                    let lower = normalized.lowercased()
                    if seen.insert(lower).inserted {
                        parts.append(normalized)
                        totalChars += normalized.count + 1
                        if totalChars >= maxChars {
                            break
                        }
                    }
                }
            }
        }

        if depth < 6 {
            for child in axAttributeChildren(node) {
                queue.append((child, depth + 1))
            }
        }
    }
    return parts.joined(separator: " ")
}

/// Captures the latest spatially aligned messages directly above a generic attach button using
/// bottom-up reverse DFS with early stop. Only invoked after an NSOpenPanel is detected.
private func collectRecentConversationText(
    appPID: pid_t,
    hitElement: AXUIElement?,
    hitFrame: CGRect?,
    sectionFrame: CGRect?,
    clickedIsMenu: Bool,
    activePanel: AXUIElement,
    maxChars: Int = 600,
    maxSnippets: Int = 8
) -> ConversationCaptureResult {
    guard let anchorFrame = hitFrame ?? sectionFrame else {
        return ConversationCaptureResult(text: "", snippetCount: 0, containerSize: nil)
    }

    let band = UploadContext.conversationColumnBand(
        anchorMinX: Double(anchorFrame.minX),
        sectionMinX: sectionFrame.map { Double($0.minX) },
        sectionWidth: sectionFrame.map { Double($0.width) },
        clickedIsMenu: clickedIsMenu
    )
    let minX = CGFloat(band.minX)
    let maxX = CGFloat(band.maxX)

    // Locate the lowest ancestor container extending above the compose bar (preferring a thread column/drawer).
    var searchRoot: AXUIElement?
    var containerSize: CGSize?
    if let hitElement {
        var current: AXUIElement? = hitElement
        var webAreaFallback: AXUIElement?
        for _ in 0..<12 {
            guard let el = current, let parent = axAttributeElement(el, kAXParentAttribute) else { break }
            let pRole = axAttributeString(parent, kAXRoleAttribute) ?? ""
            if pRole == kAXWindowRole || pRole == kAXApplicationRole {
                break
            }
            if pRole == "AXWebArea" {
                webAreaFallback = parent
                break
            }
            if let frame = axFrame(parent),
               frame.height >= 220,
               frame.minY <= anchorFrame.minY - 120 {
                searchRoot = parent
                containerSize = frame.size
                if frame.width <= 1100 {
                    break
                }
            }
            current = parent
        }
        if searchRoot == nil, let webArea = webAreaFallback {
            searchRoot = webArea
            containerSize = axFrame(webArea)?.size
        }
    }

    if searchRoot == nil {
        let appEl = AXUIElementCreateApplication(appPID)
        if let win = axAttributeElement(appEl, kAXFocusedWindowAttribute) {
            searchRoot = win
            containerSize = axFrame(win)?.size
        }
    }
    guard let root = searchRoot else {
        return ConversationCaptureResult(text: "", snippetCount: 0, containerSize: nil)
    }

    let skipSubtreeRoles: Set<String> = [
        kAXSheetRole, "AXDialog", kAXButtonRole, "AXImage", "AXToolbar",
        "AXMenuBar", "AXMenu", "AXPopUpButton",
    ]
    // LIFO stack with children pushed in forward order visits the last/bottom-most children first
    // (floating chat overlay at end of <body> and newest messages at the bottom of the thread).
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    var snippets: [(text: String, frame: CGRect)] = []
    var seen = Set<String>()
    var collectedChars = 0

    while let (node, depth) = stack.popLast(), visited < 450 {
        visited += 1

        if CFEqual(node, activePanel) {
            continue
        }
        let role = axAttributeString(node, kAXRoleAttribute) ?? ""
        if depth > 0, skipSubtreeRoles.contains(role) {
            continue
        }

        if role == kAXStaticTextRole || role == "AXHeading" {
            if let frame = axFrame(node),
               frame.maxY <= anchorFrame.maxY + 24,
               frame.minY >= anchorFrame.minY - 520,
               frame.maxX >= minX,
               frame.minX <= maxX,
               let raw = axLabel(for: node) {
                let normalized = raw.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !normalized.isEmpty, normalized.count <= 400, seen.insert(normalized.lowercased()).inserted {
                    snippets.append((normalized, frame))
                    collectedChars += normalized.count + 1
                    if snippets.count >= maxSnippets || collectedChars >= maxChars {
                        break
                    }
                }
            }
        } else if role == kAXTextAreaRole {
            if let frame = axFrame(node),
               frame.maxY <= anchorFrame.maxY + 24,
               frame.minY >= anchorFrame.minY - 520,
               frame.maxX >= minX,
               frame.minX <= maxX,
               let val = axAttributeString(node, kAXValueAttribute) {
                let placeholder = axAttributeString(node, "AXPlaceholderValue") ?? ""
                let normalized = val.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !normalized.isEmpty, normalized.count <= 400, normalized != placeholder,
                   seen.insert(normalized.lowercased()).inserted {
                    snippets.append((normalized, frame))
                    collectedChars += normalized.count + 1
                    if snippets.count >= maxSnippets || collectedChars >= maxChars {
                        break
                    }
                }
            }
        }

        if depth < 16 {
            for child in axAttributeChildren(node) {
                stack.append((child, depth + 1))
            }
        }
    }

    snippets.sort {
        if abs($0.frame.minY - $1.frame.minY) > 4 {
            return $0.frame.minY < $1.frame.minY
        }
        return $0.frame.minX < $1.frame.minX
    }

    let joined = snippets.map(\.text).joined(separator: "\n")
    let finalText: String
    if joined.count <= maxChars {
        finalText = joined
    } else {
        let suffix = String(joined.suffix(maxChars))
        if let nl = suffix.firstIndex(of: "\n") {
            let after = suffix[suffix.index(after: nl)...].trimmingCharacters(in: .whitespacesAndNewlines)
            finalText = after.isEmpty ? suffix : after
        } else {
            finalText = suffix
        }
    }
    return ConversationCaptureResult(text: finalText, snippetCount: snippets.count, containerSize: containerSize)
}

@discardableResult
private func selectSearchScopeButton(in panel: AXUIElement, folderName: String) -> Bool {
    let target = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !target.isEmpty else { return false }
    let quoteChars = CharacterSet(charactersIn: "\"\u{201C}\u{201D}' ")
    let nodes = collectTree(panel, maxDepth: 8, maxNodes: 300)
    for node in nodes {
        let role = axAttributeString(node, kAXRoleAttribute) ?? ""
        guard role == kAXRadioButtonRole || role == kAXButtonRole else { continue }
        guard let label = axLabel(for: node) else { continue }
        let cleaned = label.trimmingCharacters(in: quoteChars)
        if cleaned.caseInsensitiveCompare(target) == .orderedSame {
            if axAttributeBool(node, kAXSelectedAttribute) || axAttributeString(node, kAXValueAttribute) == "1" {
                return true
            }
            return AXUIElementPerformAction(node, kAXPressAction as CFString) == .success
        }
    }
    return false
}

@discardableResult
private func selectSidebarLabel(in panel: AXUIElement, candidateLabels: [String]) -> Bool {
    let targets = candidateLabels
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
            guard let container = axAttributeElement(targetRow, kAXParentAttribute),
                  axAttributeString(container, kAXSubroleAttribute) == "AXSourceList"
                    || axAttributeString(container, "AXIdentifier")?.lowercased().contains("sidebar") == true else { continue }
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

@discardableResult
private func populateSearchField(in panel: AXUIElement, tag: String) -> Bool {
    populateSearchQuery(in: panel, query: "tag:\(tag)")
}

@discardableResult
private func populateSearchQuery(in panel: AXUIElement, query: String) -> Bool {
    let nodes = collectTree(panel, maxDepth: 7, maxNodes: 260)
    for node in nodes {
        let role = axAttributeString(node, kAXRoleAttribute) ?? ""
        let subrole = axAttributeString(node, kAXSubroleAttribute) ?? ""
        if subrole == kAXSearchFieldSubrole || (role == kAXTextFieldRole && subrole.lowercased().contains("search")) {
            guard (axAttributeString(node, kAXValueAttribute) ?? "").isEmpty else { return false }
            _ = AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            if AXUIElementSetAttributeValue(node, kAXValueAttribute as CFString, query as CFTypeRef) == .success {
                _ = AXUIElementPerformAction(node, kAXConfirmAction as CFString)
                return true
            }
        }
    }
    return false
}

@discardableResult
private func clearSearchField(in panel: AXUIElement) -> Bool {
    let nodes = collectTree(panel, maxDepth: 7, maxNodes: 260)
    for node in nodes {
        let role = axAttributeString(node, kAXRoleAttribute) ?? ""
        let subrole = axAttributeString(node, kAXSubroleAttribute) ?? ""
        if subrole == kAXSearchFieldSubrole || (role == kAXTextFieldRole && subrole.lowercased().contains("search")) {
            // Prefer pressing the search field's native clear button if present
            if let cancelBtn = axAttributeElement(node, kAXCancelButtonAttribute),
               AXUIElementPerformAction(cancelBtn, kAXPressAction as CFString) == .success {
                return true
            }
            for child in axAttributeChildren(node) {
                let cRole = axAttributeString(child, kAXRoleAttribute) ?? ""
                let cDesc = (axAttributeString(child, kAXDescriptionAttribute) ?? "").lowercased()
                if cRole == kAXButtonRole && (cDesc.contains("cancel") || cDesc.contains("clear")) {
                    if AXUIElementPerformAction(child, kAXPressAction as CFString) == .success {
                        return true
                    }
                }
            }
            _ = AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            if AXUIElementSetAttributeValue(node, kAXValueAttribute as CFString, "" as CFTypeRef) == .success {
                _ = AXUIElementPerformAction(node, kAXConfirmAction as CFString)
                return true
            }
        }
    }
    return false
}

private func clearAppliedFilter(
    in panel: AXUIElement,
    mode: AppliedFilterMode,
    watchDirectoryURL: URL
) {
    switch mode {
    case .searchField:
        _ = clearSearchField(in: panel)
    case .sidebar:
        let restored = selectSidebarLabel(
            in: panel,
            candidateLabels: [watchDirectoryURL.lastPathComponent, "Downloads"]
        )
        if !restored {
            _ = clearSearchField(in: panel)
        }
    }
}

// MARK: - Compact Auto-Fading Filter Indicator Pill

final class FilterIndicatorController {
    private let panel: NSPanel
    private var autoDismissTask: Task<Void, Never>?
    var onClearRequested: (() -> Void)?
    var onFileSelected: ((MatchedFile) -> Void)?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 34),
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
    }

    func show(label: String, quickPicks: [MatchedFile] = [], anchorFrame: CGRect?) {
        autoDismissTask?.cancel()

        let indicatorView = FilterIndicatorView(
            label: label,
            quickPicks: quickPicks,
            onSelectFile: { [weak self] file in
                self?.onFileSelected?(file)
            },
            onClear: { [weak self] in
                self?.hide()
                if quickPicks.isEmpty { self?.onClearRequested?() }
            },
            onHoverChanged: { [weak self] hovering in
                guard let self else { return }
                if hovering {
                    self.autoDismissTask?.cancel()
                } else {
                    self.scheduleAutoDismiss(after: 1.5)
                }
            }
        )

        let hosting = NSHostingView(rootView: indicatorView)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        let size = hosting.fittingSize
        let origin = centeredOrigin(for: size, anchorFrame: anchorFrame)

        panel.contentView = hosting
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()

        scheduleAutoDismiss(after: quickPicks.isEmpty ? 3.5 : 5.5)
    }

    func hide() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }

    private func scheduleAutoDismiss(after seconds: Double) {
        autoDismissTask?.cancel()
        autoDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    private func centeredOrigin(for size: NSSize, anchorFrame: CGRect?) -> CGPoint {
        let primaryScreen = NSScreen.screens.first
        let primaryHeight = primaryScreen?.frame.height ?? 900
        let visible = primaryScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = visible.midX - size.width / 2
        var y = visible.maxY - size.height - 24

        if let anchorFrame {
            let cocoaTop = primaryHeight - anchorFrame.minY
            x = anchorFrame.midX - size.width / 2
            y = cocoaTop + 10
        }

        let clampedX = min(max(x, visible.minX + 12), visible.maxX - size.width - 12)
        let clampedY = min(max(y, visible.minY + 12), visible.maxY - size.height - 12)
        return CGPoint(x: clampedX, y: clampedY)
    }
}

// MARK: - UploadPickerMonitor

final class UploadPickerMonitor {
    private static let logger = Logger(subsystem: "com.kondo.app", category: "UploadPickerMonitor")

    private let indicator = FilterIndicatorController()
    private var globalClickMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?
    private var pollTimer: Timer?
    private let catalog: FileCatalog
    private var retrieval: Task<Void, Never>?
    private var lastClick: ClickSnapshot?
    private var lastClickElement: AXUIElement?
    private var lastNonPanelApp: NSRunningApplication?
    private var handledPanelHash: Int?
    private var activePanel: AXUIElement?
    private var activeFilterMode: AppliedFilterMode?
    private var ownerPID: pid_t?
    private var isRunning = false
    private var loggedWaitingForAccessibility = false

    private var configProvider: () -> KondoConfig
    private var engineProvider: () -> (any DecisionEngine)?
    var onPrediction: ((UploadPrediction) -> Void)?
    /// Fired with (file name, domain) when the user confirms a file in an upload panel,
    /// so repeat uploads to the same site can be ranked first next time.
    var onUploadConfirmed: ((String, String) -> Void)?
    /// Supplies the file paths previously confirmed for a domain, most recent first.
    var recentUploadsProvider: ((String) async -> [String])?
    private var activePanelDomain = ""
    private var latestPanelSelection: [String]?

    init(
        catalog: FileCatalog,
        configProvider: @escaping () -> KondoConfig,
        engineProvider: @escaping () -> (any DecisionEngine)?
    ) {
        self.catalog = catalog
        self.configProvider = configProvider
        self.engineProvider = engineProvider

        indicator.onClearRequested = { [weak self] in
            guard let self,
                  let panel = self.activePanel,
                  let mode = self.activeFilterMode else { return }
            let watchURL = self.configProvider().watchDirectoryURL
            clearAppliedFilter(in: panel, mode: mode, watchDirectoryURL: watchURL)
            self.activeFilterMode = nil
        }

        indicator.onFileSelected = { [weak self] file in
            guard let self, let panel = self.activePanel else { return }
            let config = self.configProvider()
            var mode: AppliedFilterMode?
            let savedSearchURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Saved Searches/Kondo Matches.savedSearch")
            let saved: Void? = try? FinderTags.writeDynamicSavedSearch(
                to: savedSearchURL,
                keywords: [],
                fileNames: [file.name],
                scopeURLs: config.captureDirectoryURLs
            )
            if saved != nil, selectSidebarLabel(in: panel, candidateLabels: ["Kondo Matches"]) {
                mode = .sidebar
            } else if config.autoSearchOpenPanel {
                let query = Self.buildSearchQuery(for: [file])
                if !query.isEmpty, populateSearchQuery(in: panel, query: query) {
                    mode = .searchField
                    if let root = UploadPrediction.singleContainingRoot(for: [file], roots: config.captureDirectoryURLs) {
                        Task { @MainActor [weak self] in
                            try? await Task.sleep(for: .milliseconds(150))
                            guard let self, let livePanel = self.activePanel else { return }
                            _ = selectSearchScopeButton(in: livePanel, folderName: root.lastPathComponent)
                        }
                    }
                }
            }
            if let mode {
                self.activeFilterMode = mode
                self.indicator.show(label: file.name, quickPicks: [], anchorFrame: axFrame(panel))
            }
        }
    }

    /// Starts passive monitoring. Never prompts for Accessibility permission on launch.
    func start() {
        guard !isRunning else { return }
        isRunning = true

        // Proactively enable browser AX on activation and immediately dismiss indicator on app switches.
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                guard let self, let app else { return }
                self.handleAppActivated(app)
            }
        }

        if configProvider().uploadFilteringEnabled, let currentFront = NSWorkspace.shared.frontmostApplication, AccessibilityTools.isTrusted() {
            let appEl = AXUIElementCreateApplication(currentFront.processIdentifier)
            enableAppAccessibilityIfNeeded(currentFront, appElement: appEl)
            let bid = (currentFront.bundleIdentifier ?? "").lowercased()
            if currentFront.processIdentifier != ProcessInfo.processInfo.processIdentifier,
               !bid.contains("openandsavepanelservice") {
                lastNonPanelApp = currentFront
            }
        }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            let loc = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self, self.configProvider().uploadFilteringEnabled, AccessibilityTools.isTrusted() else { return }
                let point = CGPoint(x: loc.x, y: (NSScreen.screens.first?.frame.height ?? 0) - loc.y)
                if self.activePanel.flatMap(axFrame)?.contains(point) == true {
                    self.retrieval?.cancel()
                }
                self.lastClick = nil
                self.lastClickElement = nil
                if let captured = captureClickSnapshot(at: loc) {
                    self.lastClick = captured.snapshot
                    self.lastClickElement = captured.hitElement
                    self.trackPanelSelection(clickLoc: point, hit: captured.hitElement)
                }
            }
        }

        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        Self.logger.info("UploadPickerMonitor started")
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let observer = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceObserver = nil
        }
        pollTimer?.invalidate()
        pollTimer = nil
        dismissActivePanel()
        Self.logger.info("UploadPickerMonitor stopped")
    }

    private func handleAppActivated(_ app: NSRunningApplication) {
        if configProvider().uploadFilteringEnabled, AccessibilityTools.isTrusted() {
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            enableAppAccessibilityIfNeeded(app, appElement: appEl)
        }
        let pid = app.processIdentifier
        let bid = (app.bundleIdentifier ?? "").lowercased()
        let isKondo = pid == ProcessInfo.processInfo.processIdentifier
        let isOpenPanelXPC = bid.contains("openandsavepanelservice")
        if !isKondo && !isOpenPanelXPC {
            lastNonPanelApp = app
        }
        if let ownerPID, pid != ownerPID, !isKondo, !isOpenPanelXPC {
            dismissActivePanel()
        }
    }

    private func dismissActivePanel() {
        retrieval?.cancel()
        handledPanelHash = nil
        activePanel = nil
        activeFilterMode = nil
        ownerPID = nil
        lastClickElement = nil
        activePanelDomain = ""
        latestPanelSelection = nil
        indicator.hide()
    }

    /// Tracks the open panel's file selection on every click inside it, and records the
    /// confirmed file when the click lands on the panel's confirm button, before the
    /// panel can close. Best-effort: if the AX read fails, no memory is recorded and
    /// nothing else changes.
    private func trackPanelSelection(clickLoc: CGPoint, hit: AXUIElement?) {
        guard let panel = activePanel,
              let panelFrame = axFrame(panel),
              panelFrame.contains(clickLoc) else { return }
        latestPanelSelection = selectedFilenames(in: panel)
        guard let hit else { return }
        let role = axAttributeString(hit, kAXRoleAttribute) ?? ""
        let title = (axAttributeString(hit, kAXTitleAttribute) ?? "").lowercased()
        guard role == kAXButtonRole,
              ["open", "choose", "upload", "select", "attach"].contains(title),
              let name = latestPanelSelection?.first,
              !name.isEmpty,
              !activePanelDomain.isEmpty else { return }
        Self.logger.info(
            "Confirmed upload on \(self.activePanelDomain, privacy: .private(mask: .hash))"
        )
        onUploadConfirmed?(name, activePanelDomain)
    }

    /// Selected row names from an open panel's file outline, or nil when none can be read.
    private func selectedFilenames(in panel: AXUIElement) -> [String]? {
        let nodes = collectTree(panel, maxDepth: 7, maxNodes: 220)
        let rows = nodes.filter {
            axAttributeString($0, kAXRoleAttribute) == kAXOutlineRole &&
            axAttributeString($0, kAXSubroleAttribute) != "AXSourceList" &&
            axAttributeString($0, "AXIdentifier")?.lowercased().contains("sidebar") != true
        }.flatMap { axAttributeChildren($0, "AXSelectedRows") }
        guard !rows.isEmpty else { return nil }
        return rows.compactMap { row in
            if let value = axAttributeString(row, kAXValueAttribute) { return value }
            for child in axAttributeChildren(row) {
                if let text = axAttributeString(child, kAXValueAttribute)
                    ?? axAttributeString(child, kAXTitleAttribute) {
                    return text
                }
            }
            return nil
        }
    }

    private static func freshFileSnapshots(from files: [CatalogFile]) -> [MatchedFile] {
        let cutoff = Date().timeIntervalSince1970 - 600
        return files.filter { max($0.modified, $0.added).timeIntervalSince1970 >= cutoff }
            .map { file in
                MatchedFile(
                    path: file.id,
                    name: file.name,
                    tags: file.tags,
                    modifiedTimestamp: max(file.modified, file.added).timeIntervalSince1970,
                    matchScore: 0
                )
            }
    }

    private func tick() {
        let config = configProvider()
        let trusted = config.uploadFilteringEnabled && AccessibilityTools.isTrusted()
        if config.uploadFilteringEnabled, !trusted, !loggedWaitingForAccessibility {
            // The app surfaces this via the menu bar badge and Settings; log it so it's visible in Console too.
            Self.logger.notice("Upload helper is on but paused: waiting for Accessibility access")
            loggedWaitingForAccessibility = true
        } else if trusted || !config.uploadFilteringEnabled {
            loggedWaitingForAccessibility = false
        }
        guard trusted else {
            lastClick = nil
            lastClickElement = nil
            if handledPanelHash != nil {
                dismissActivePanel()
            }
            return
        }

        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        if front.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return
        }

        if let click = lastClick, Date().timeIntervalSince(click.timestamp) > 4 {
            lastClick = nil
            lastClickElement = nil
        }
        let isPanelService = front.bundleIdentifier?.lowercased().contains("openandsavepanelservice") == true
        if !isPanelService, lastClick?.pid != front.processIdentifier {
            lastClick = nil
            lastClickElement = nil
        }
        let recentClickActive = lastClick != nil
        let allowXPC = isBrowserApp(front) || isElectronOrWebViewApp(front) || recentClickActive

        guard let found = findOpenPanel(frontmost: front, allowXPCFallback: allowXPC) else {
            if handledPanelHash != nil {
                dismissActivePanel()
            }
            return
        }

        let panelHash = Int(CFHash(found.panel))
        guard handledPanelHash != panelHash else { return }
        let savedClick = lastClick
        let savedClickElement = lastClickElement
        dismissActivePanel()
        handledPanelHash = panelHash
        activePanel = found.panel
        activeFilterMode = nil
        ownerPID = front.processIdentifier

        let frame = axFrame(found.panel)
        let snapshot: ClickSnapshot
        if let click = savedClick, Date().timeIntervalSince(click.timestamp) < 1.5,
           !isPanelService || click.pid == lastNonPanelApp?.processIdentifier {
            snapshot = click
        } else {
            let fallbackApp = isPanelService ? (lastNonPanelApp ?? front) : front
            let frontEl = AXUIElementCreateApplication(fallbackApp.processIdentifier)
            let targetWin = nonPanelWindow(for: frontEl, excluding: found.panel)
            let winTitle = targetWin.flatMap { axAttributeString($0, kAXTitleAttribute) } ?? ""
            let urlStr = extractBrowserURL(from: frontEl, hitElement: nil, preferredWindow: targetWin)
            snapshot = ClickSnapshot(
                pid: fallbackApp.processIdentifier,
                timestamp: Date(),
                appName: fallbackApp.localizedName ?? "",
                windowTitle: winTitle,
                pageURL: urlStr,
                buttonLabel: "",
                nearbyText: "",
                hitFrame: nil,
                sectionFrame: nil,
                clickedIsMenu: false
            )
        }

        let watchURL = config.watchDirectoryURL
        let autoSearch = config.autoSearchOpenPanel
        let engine = engineProvider()

        let baseContext = UploadContext(
            buttonLabel: snapshot.buttonLabel,
            windowTitle: snapshot.windowTitle,
            appName: snapshot.appName,
            nearbyText: snapshot.nearbyText,
            pageURL: snapshot.pageURL
        )
        let convCapture = baseContext.isGenericButtonLabel
            ? collectRecentConversationText(
                appPID: snapshot.pid,
                hitElement: savedClickElement,
                hitFrame: snapshot.hitFrame,
                sectionFrame: snapshot.sectionFrame,
                clickedIsMenu: snapshot.clickedIsMenu,
                activePanel: found.panel
            )
            : ConversationCaptureResult(text: "", snippetCount: 0, containerSize: nil)
        let ctx = UploadContext(
            buttonLabel: snapshot.buttonLabel,
            windowTitle: snapshot.windowTitle,
            appName: snapshot.appName,
            nearbyText: snapshot.nearbyText,
            pageURL: snapshot.pageURL,
            conversationText: convCapture.text
        )
        activePanelDomain = ctx.uploadDomain

        let containerDesc: String = if let sz = convCapture.containerSize {
            "\(Int(sz.width.rounded()))x\(Int(sz.height.rounded()))"
        } else {
            "none"
        }
        Self.logger.info(
            "OpenPanel context app=\(snapshot.appName, privacy: .public) genericButton=\(ctx.isGenericButtonLabel, privacy: .public) ambiguousSurface=\(ctx.isAmbiguousSurface, privacy: .public) clickedIsMenu=\(snapshot.clickedIsMenu, privacy: .public) buttonChars=\(snapshot.buttonLabel.count, privacy: .public) nearbyChars=\(snapshot.nearbyText.count, privacy: .public) convSnippets=\(convCapture.snippetCount, privacy: .public) convChars=\(convCapture.text.count, privacy: .public) container=\(containerDesc, privacy: .public)"
        )

        lastClick = nil
        lastClickElement = nil
        retrieval = Task { [weak self, catalog] in
            let domain = ctx.uploadDomain
            let recentUploads = domain.isEmpty
                ? []
                : (await self?.recentUploadsProvider?(domain) ?? [])
            let prediction = await UploadPredictor.predict(
                context: ctx,
                watchDirectoryURL: watchURL,
                config: config,
                engine: engine,
                useModel: engine != nil && ctx.isGenericButtonLabel,
                catalog: catalog,
                recentUploadPaths: recentUploads
            )
            guard !Task.isCancelled, let self, self.isRunning,
                  self.configProvider().uploadFilteringEnabled,
                  self.handledPanelHash == panelHash,
                  let panel = self.activePanel else { return }

            let cats = prediction.categoryIds.isEmpty ? "none" : prediction.categoryIds.joined(separator: ",")
            let conf = String(format: "%.2f", prediction.confidence)
            let originDesc = prediction.evidenceOrigin?.rawValue ?? "none"

            guard AccessibilityTools.isTrusted() else { return }
            let files = await catalog.snapshot()
            let recentFiles = Self.freshFileSnapshots(from: files)
            guard !Task.isCancelled, self.isRunning, self.handledPanelHash == panelHash,
                  self.configProvider().uploadFilteringEnabled,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == self.ownerPID else { return }
            let suppression = prediction.filterSuppressionReason(
                context: ctx, config: config, recentFiles: recentFiles
            )
            guard suppression == nil,
                  let strategy = prediction.openPanelFilterStrategy(
                      context: ctx, config: config, recentFiles: recentFiles
                  ) else {
                // Never filter a file dialog to an empty state, and never on context the
                // surface doesn't support. Staying silent is the abstention path.
                Self.logger.info(
                    "OpenPanel decision source=\(prediction.source, privacy: .public) origin=\(originDesc, privacy: .public) categories=\(cats, privacy: .public) confidence=\(conf, privacy: .public) matches=\(prediction.matchedFiles.count, privacy: .public) suppressed=\(suppression?.rawValue ?? "none", privacy: .public) strategy=none applied=none"
                )
                let picks = prediction.suggestions(context: ctx, recentUploadPaths: recentUploads, catalog: files)
                if !picks.isEmpty {
                    self.indicator.show(label: prediction.displayLabel.isEmpty ? "previous files" : prediction.displayLabel, quickPicks: picks, anchorFrame: frame)
                }
                return
            }

            let elapsed = Date().timeIntervalSince(snapshot.timestamp)
            guard elapsed < 2,
                  CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) > elapsed,
                  !collectTree(panel, maxDepth: 7, maxNodes: 260).contains(where: {
                      axAttributeString($0, kAXSubroleAttribute) == kAXSearchFieldSubrole &&
                      !(axAttributeString($0, kAXValueAttribute) ?? "").isEmpty
                  }) else { return }
            var appliedMode: AppliedFilterMode?
            let scopeFiles: [MatchedFile]
            let strategyDesc: String
            switch strategy {
            case .focusedFiles(let targetFiles):
                strategyDesc = "focused"
                scopeFiles = targetFiles
                // Fine-grained acceptable document list or focused company/context match(es)
                let savedSearchURL = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Saved Searches/Kondo Matches.savedSearch")
                let saved: Void? = try? FinderTags.writeDynamicSavedSearch(
                    to: savedSearchURL,
                    keywords: [],
                    fileNames: targetFiles.map(\.name),
                    scopeURLs: config.captureDirectoryURLs
                )
                if saved != nil, selectSidebarLabel(in: panel, candidateLabels: ["Kondo Matches"]) {
                    appliedMode = .sidebar
                } else if autoSearch {
                    let query = Self.buildSearchQuery(for: targetFiles)
                    if !query.isEmpty, populateSearchQuery(in: panel, query: query) {
                        appliedMode = .searchField
                    }
                }
            case .categoryTag(let firstTag):
                strategyDesc = "tag"
                scopeFiles = prediction.matchedFiles
                if config.captureDirectoryURLs.count == 1, selectSidebarLabel(in: panel, candidateLabels: ["Downloads - \(firstTag)"]) {
                    appliedMode = .sidebar
                } else if autoSearch, populateSearchField(in: panel, tag: firstTag) {
                    appliedMode = .searchField
                }
            }

            if appliedMode == .searchField, config.captureDirectoryURLs.count == 1,
               let commonRoot = UploadPrediction.singleContainingRoot(for: scopeFiles, roots: config.captureDirectoryURLs) {
                try? await Task.sleep(for: .milliseconds(150))
                if !Task.isCancelled, self.isRunning, self.handledPanelHash == panelHash, let livePanel = self.activePanel {
                    _ = selectSearchScopeButton(in: livePanel, folderName: commonRoot.lastPathComponent)
                }
            }

            guard self.handledPanelHash == panelHash, self.isRunning else { return }
            let appliedDesc = appliedMode?.logName ?? "none"
            let focusedCount = prediction.focusedMatches?.count ?? 0
            Self.logger.info(
                "OpenPanel decision source=\(prediction.source, privacy: .public) origin=\(originDesc, privacy: .public) categories=\(cats, privacy: .public) confidence=\(conf, privacy: .public) matches=\(prediction.matchedFiles.count, privacy: .public) focused=\(focusedCount, privacy: .public) strategy=\(strategyDesc, privacy: .public) applied=\(appliedDesc, privacy: .public)"
            )

            // Only show the quiet confirmation pill when Kondo actually filtered the dialog.
            guard let appliedMode else { return }
            self.activeFilterMode = appliedMode
            self.onPrediction?(prediction)
            self.indicator.show(label: prediction.displayLabel, anchorFrame: frame)
        }
    }

    private static func buildSearchQuery(for files: [MatchedFile]) -> String {
        let matchedNames = files.map { file -> String in
            let safeName = file.name.replacingOccurrences(of: "\"", with: " ")
            return "\"\(safeName)\""
        }
        return matchedNames.joined(separator: " OR ")
    }
}
