import AppKit
import KondoCore
import SwiftUI

struct KondoIcon: View {
    let size: CGFloat

    private static let image = Bundle.main.url(forResource: "AppIcon", withExtension: "png")
        .flatMap(NSImage.init(contentsOf:)) ?? NSApp.applicationIconImage ?? NSImage()

    static func menuBarImage() -> NSImage {
        let icon = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
            image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1,
                       respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            return true
        }
        icon.isTemplate = false
        icon.accessibilityDescription = "Kondo"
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
            Text(explanation)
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

    private var explanation: String {
        switch state.config.mode {
        case .tags: "Add Finder tags and leave files in place."
        case .folders: "Move files into category folders without adding tags."
        case .both: "Add Finder tags and move files into category folders."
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

    var body: some View {
        Toggle("Find matching files in upload dialogs", isOn: $state.config.uploadHelperEnabled)
            .onChange(of: state.config.uploadHelperEnabled) { state.saveConfig() }
        Toggle("Filter the file list automatically", isOn: $state.config.autoFilterOpenPanel)
            .disabled(!state.config.uploadHelperEnabled)
            .onChange(of: state.config.autoFilterOpenPanel) { state.saveConfig() }

        LabeledContent {
            if state.isAccessibilityTrusted {
                Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
            } else {
                Button("Open System Settings…") { state.requestAccessibilityPermission() }
                    .disabled(!state.config.uploadHelperEnabled)
            }
        } label: {
            Text("Accessibility access")
            Text("Kondo uses this permission to read upload prompts and control the file dialog.")
        }
    }
}

struct ModelControls: View {
    let state: AppState

    var body: some View {
        LabeledContent {
            if state.isModelReady {
                Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if state.isDownloadingModel {
                if let progress = state.downloadProgress {
                    ProgressView(value: progress.fractionCompleted)
                        .frame(width: 105)
                        .help(progress.currentFile)
                    Text(progress.fractionCompleted, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                }
            } else {
                Button(state.downloadError == nil ? "Download Model" : "Try Again") {
                    state.downloadModel()
                }
                .buttonStyle(.borderedProminent)
            }
        } label: {
            Text("On-device model")
            Text(state.isModelReady ? "Liquid AI d1-2B running locally on this Mac." : "Liquid AI d1-2B (~1.3 GB) for local on-device decisions.")
        }
        if let error = state.downloadError {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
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
