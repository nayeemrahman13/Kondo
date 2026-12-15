import AppKit
import KondoCore
import SwiftUI

struct KondoIcon: View {
    let size: CGFloat

    private static let image = Bundle.main.url(forResource: "AppIcon", withExtension: "png")
        .flatMap(NSImage.init(contentsOf:)) ?? NSApp.applicationIconImage ?? NSImage()

    /// `needsAttention` adds a small orange dot, cut out of the icon so it stays legible on any menu bar.
    static func menuBarImage(needsAttention: Bool = false) -> NSImage {
        let icon = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
            image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1,
                       respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            if needsAttention, let context = NSGraphicsContext.current {
                let dot = NSRect(x: bounds.maxX - 7, y: bounds.maxY - 7, width: 7, height: 7)
                context.compositingOperation = .clear
                NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
                context.compositingOperation = .sourceOver
                NSColor.systemOrange.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            return true
        }
        icon.isTemplate = false
        icon.accessibilityDescription = needsAttention ? "Kondo, needs attention" : "Kondo"
        return icon
    }

    var body: some View {
        Image(nsImage: Self.image)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct FolderAccess: View {
    let state: AppState

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "folder.fill")
                .font(.title)
                .foregroundStyle(.blue.gradient)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.config.watchDirectoryURL.lastPathComponent).font(.headline)
                Text(state.config.watchDirectoryPath)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(state.config.watchDirectoryPath)
            }
            Spacer()
            if state.hasDownloadsAccess {
                Label("Access granted", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            } else {
                Button("Check Again") { state.checkDownloadsFolderAccess() }
            }
        }
        if !state.hasDownloadsAccess {
            Text("Allow Kondo to read this folder in System Settings › Privacy & Security › Files & Folders.")
                .font(.callout)
        }
    }
}

struct OrganizationControls: View {
    @Bindable var state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 14) {
            Picker("Organize by", selection: $state.config.mode) {
                Text("Finder Tags").tag(OrganizationMode.tags)
                Text("Subfolders").tag(OrganizationMode.folders)
                Text("Tags & Folders").tag(OrganizationMode.both)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .onChange(of: state.config.mode) { state.saveConfig() }

            example
            Text(state.config.mode.subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6)

        Toggle(isOn: $state.config.tagSensitive) {
            Text("Tag sensitive files")
            Text("Add a red Sensitive tag to tax, banking, and ID documents.")
        }
        .disabled(state.config.mode == .folders)
        .onChange(of: state.config.tagSensitive) { state.saveConfig() }

        Toggle(isOn: $state.config.tagActions) {
            Text("Tag action & obligation files")
            Text("Add Needs Action, Ready to Expense, and Tax Relevant tags for Finder Group By → Tags.")
        }
        .disabled(state.config.mode == .folders)
        .onChange(of: state.config.tagActions) { state.saveConfig() }

        Toggle(isOn: Binding(
            get: { state.config.maxTags <= 1 },
            set: {
                state.config.maxTags = $0 ? 1 : 3
                state.saveConfig()
            }
        )) {
            Text("One category tag per file")
            Text("Keeps Finder Group By → Tags clean so files don’t repeat across multiple categories.")
        }
        .disabled(state.config.mode == .folders)

        if state.config.mode != .folders {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Label {
                    Text("In Finder, press ⌃⌘7 (View → Group By → Tags) — or right-click Desktop → Use Stacks → Group Stacks By → Tags — to browse by category without moving files.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "rectangle.3.group")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Open Downloads") {
                    NSWorkspace.shared.open(state.config.watchDirectoryURL)
                }
                .buttonStyle(.link)
                .fixedSize()
            }
            .padding(.top, 2)
        }
    }

    private var example: some View {
        let category = state.config.category(for: "receipts")
        let mode = state.config.mode
        return HStack(spacing: 14) {
            Label("Invoice.pdf", systemImage: "doc.text")
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            HStack(spacing: 6) {
                if mode != .tags {
                    Image(systemName: "folder.fill").foregroundStyle(.blue.gradient)
                }
                if mode != .folders {
                    Circle().fill(category.tagColor.color).frame(width: 10, height: 10)
                }
                Text(category.displayName).fontWeight(.medium)
            }
            .id(mode)
            .transition(.opacity)
        }
        .frame(maxWidth: .infinity, minHeight: 54)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(.linearGradient(colors: [.blue.opacity(0.09), .orange.opacity(0.08)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: mode)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Example category for Invoice.pdf is \(category.displayName)")
    }
}

struct UploadControls: View {
    @Bindable var state: AppState
    /// Makes "Open System Settings…" the window's default (Return) action while access is missing.
    var permissionIsDefaultAction = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum PermissionState { case notNeeded, granted, required }

    private var permissionState: PermissionState {
        if !state.config.uploadFilteringEnabled { return .notNeeded }
        return state.uploadHelperNeedsAccessibility ? .required : .granted
    }

    var body: some View {
        Toggle("Find matching files in upload dialogs", isOn: $state.config.uploadHelperEnabled.animation(permissionAnimation))
            .onChange(of: state.config.uploadHelperEnabled) { state.saveConfig() }
        Toggle("Filter the file list automatically", isOn: $state.config.autoFilterOpenPanel)
            .disabled(!state.config.uploadHelperEnabled)
            .onChange(of: state.config.autoFilterOpenPanel) { state.saveConfig() }

        Group {
            switch permissionState {
            case .required:
                AccessibilityRequiredCard(state: state, isDefaultAction: permissionIsDefaultAction)
            case .granted:
                LabeledContent {
                    Label("Granted", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .symbolEffect(.bounce, options: .nonRepeating, value: state.isAccessibilityTrusted)
                } label: {
                    Text("Accessibility access")
                    Text("The upload helper is ready to use.")
                }
            case .notNeeded:
                LabeledContent {
                    Text("Not needed").foregroundStyle(.secondary)
                } label: {
                    Text("Accessibility access")
                    Text("Only automatic upload filtering needs this permission.")
                }
            }
        }
        .transition(.opacity)
        .animation(permissionAnimation, value: permissionState)
    }

    private var permissionAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 1)
    }
}

/// Shown while the upload helper is on but macOS hasn't granted Accessibility. It explains why the
/// permission matters and exactly where to turn it on; AppState polling flips it to "Granted".
struct AccessibilityRequiredCard: View {
    let state: AppState
    var isDefaultAction = false
    @State private var openedSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Allow Accessibility for the upload helper").font(.headline)
                    Text("Kondo uses it to notice upload dialogs and narrow the file list. Until you allow it, the upload helper stays paused.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                instruction(1, Text("Click **Open System Settings**."))
                instruction(2, Text("Under Privacy & Security › Accessibility, turn on **Kondo**."))
                instruction(3, Text("Come back here. This updates on its own."))
            }
            .padding(.leading, 26)

            HStack(spacing: 8) {
                if openedSettings {
                    ProgressView().controlSize(.small)
                    Text("Waiting for access…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }
                Spacer(minLength: 0)
                Button("Open System Settings…") {
                    openedSettings = true
                    state.requestAccessibilityPermission()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(isDefaultAction ? .defaultAction : nil)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }

    private func instruction(_ number: Int, _ text: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number)")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(Circle().fill(.quaternary))
                .accessibilityHidden(true)
            text
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension View {
    /// Grouped-form footers on macOS sit trailing-aligned in primary text; explanations read better
    /// as leading, secondary text under the section.
    func formFooterStyle() -> some View {
        font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SetupProgress: View {
    let state: AppState

    var body: some View {
        ProgressView(value: state.downloadProgress?.fractionCompleted ?? 0)
            .progressViewStyle(.linear)
            .accessibilityLabel("Organizing setup")
            .accessibilityValue("\(state.modelDownloadPercent ?? 0) percent")
    }
}

struct OrganizingSetupControls: View {
    let state: AppState

    var body: some View {
        LabeledContent {
            if state.isModelReady {
                Label("Ready", systemImage: "checkmark.circle.fill")
                    .labelStyle(StatusLabelStyle(tint: .green))
            } else if state.isDownloadingModel {
                HStack(spacing: 8) {
                    SetupProgress(state: state)
                        .frame(width: 105)
                    Text("\(state.modelDownloadPercent ?? 0)%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 34, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            } else {
                Button("Try Again") { state.installModel() }
            }
        } label: {
            Text("Organizing")
            if state.isModelReady {
                Text("Runs only on this Mac.")
            } else if state.isDownloadingModel {
                Text("Getting ready to organize. One-time download, about \(AppState.setupSize).")
            } else {
                Label(state.downloadError ?? "Setup hasn’t finished yet.", systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(StatusLabelStyle(tint: .orange))
            }
        }
    }
}

struct StartupControls: View {
    @Bindable var state: AppState
    let onMenuBarVisibilityChanged: (Bool) -> Void

    var body: some View {
        Toggle("Open Kondo at login", isOn: Binding(
            get: { state.config.launchAtLogin }, set: { state.setLaunchAtLogin($0) }
        ))
        Toggle(isOn: $state.config.showMenuBarIcon) {
            Text("Show Kondo in the menu bar")
            Text("You can always reopen Kondo from Applications to change settings.")
        }
        .onChange(of: state.config.showMenuBarIcon) {
            state.saveConfig()
            onMenuBarVisibilityChanged(state.config.showMenuBarIcon)
        }
    }
}

extension TagColor {
    var color: Color {
        switch self {
        case .none: .secondary.opacity(0.35)
        case .gray: .gray
        case .green: .green
        case .purple: .purple
        case .blue: .blue
        case .yellow: .yellow
        case .red: .red
        case .orange: .orange
        }
    }
}
