import KondoCore
import SwiftUI

struct SettingsView: View {
    @Bindable var state: AppState
    let onMenuBarVisibilityChanged: (Bool) -> Void

    enum Pane: String, CaseIterable {
        case downloads = "Downloads"
        case workspace = "Working Set"
        case cleanup = "Cleanup"
        case actions = "Actions"
        case categories = "Categories"
        case uploads = "Uploads"
        case activity = "Activity"
        case general = "General"

        var symbol: String {
            switch self {
            case .downloads: "arrow.down.circle"
            case .workspace: "square.stack.3d.up"
            case .cleanup: "archivebox"
            case .actions: "checklist"
            case .categories: "tag"
            case .uploads: "arrow.up.doc"
            case .activity: "clock.arrow.circlepath"
            case .general: "gearshape"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    KondoIcon(size: 34)
                    Text("Kondo").font(.title3.bold())
                }
                .padding(.leading, 16)
                .padding(.top, 18)

                List(Pane.allCases, id: \.self, selection: $state.settingsPane) { pane in
                    Label {
                        Text(pane.rawValue)
                    } icon: {
                        Image(systemName: pane.symbol)
                            .foregroundStyle(state.settingsPane == pane ? Color.primary : Color.accentColor)
                    }
                    .padding(.vertical, 6)
                    .listRowSeparator(.hidden)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 6)
            }
            .frame(width: 180)
            .background(.regularMaterial)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(state.settingsPane.rawValue)
                    .font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 22)
                    .padding(.top, 22)
                switch state.settingsPane {
                case .downloads: downloads
                case .workspace: WorkspaceControls(state: state)
                case .cleanup: LifecycleControls(state: state)
                case .actions: ActionControls(state: state)
                case .categories: categories
                case .uploads: uploads
                case .activity: activity
                case .general: general
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .formStyle(.grouped)
            .toggleStyle(.switch)
        }
        .background(.background)
        .frame(minWidth: 700, idealWidth: 740, minHeight: 490, idealHeight: 570)
    }

    private var downloads: some View {
        Form {
            if !state.isModelReady {
                Section {
                    OrganizingSetupControls(state: state)
                } header: {
                    Text(state.isDownloadingModel ? "Setup in progress" : "Organizing is paused")
                } footer: {
                    Text("You can search now. Keep Kondo open to organize new downloads when setup finishes.")
                        .formFooterStyle()
                }
            }
            Section("Watched folder") { FolderAccess(state: state) }
            Section("Organization") { OrganizationControls(state: state) }
            Section("Recent downloads") {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Organize recent files")
                        Text("Tag the 10 newest files that don't have Finder tags yet.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if state.isTaggingRecent {
                        ProgressView().controlSize(.small)
                    }
                    Button(state.isTaggingRecent ? "Organizing…" : "Organize Now") {
                        state.tagRecentDownloads()
                    }
                    // Before the model is ready the pass still covers installers,
                    // which the deterministic rule tags without any model.
                    .disabled(state.isTaggingRecent || !state.hasDownloadsAccess)
                }
                feedback
            }
        }
    }

    @ViewBuilder private var feedback: some View {
        if state.statusMessage != "Ready" {
            Text(state.statusMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    private var uploads: some View {
        Form {
            Section {
                UploadControls(state: state)
            } header: {
                Text("Upload helper")
            } footer: {
                Text("Kondo filters when the button names a file type, like “Upload résumé.” Generic buttons leave the list alone. Chat requests and files previously chosen on this site can appear as suggestions. Choose Clear to see all files again.")
                    .formFooterStyle()
            }
            if state.config.uploadFilteringEnabled && state.isAccessibilityTrusted {
                LabeledContent("Upload activity", value: state.lastPredictionSummary)
            }
        }
    }

    private var general: some View {
        Form {
            Section("File search") {
                Toggle("Use \(state.search.shortcut.displayLabel) to find files", isOn: Binding(
                    get: { state.search.enabled }, set: { state.search.setEnabled($0) }
                ))
                Picker("Shortcut", selection: Binding(
                    get: { state.search.shortcut }, set: { state.search.setShortcut($0) }
                )) {
                    ForEach(SearchShortcut.allCases) { preset in
                        Text(preset.displayLabel).tag(preset)
                    }
                }
                .disabled(!state.search.enabled)
                if state.search.enabled && !state.search.registered {
                    Text("Shortcut unavailable. Pick another preset or open search here.")
                        .foregroundStyle(.secondary)
                }
                Button("Find a File…") { state.search.toggle(state: state) }
            }
            Section("Startup") {
                StartupControls(state: state, onMenuBarVisibilityChanged: onMenuBarVisibilityChanged)
            }
            Section("Document index") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Index documents and images across your working set without renaming, tagging, or moving them.")
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if let task = state.indexing {
                            ProgressView().controlSize(.small)
                            Button("Stop") { task.cancel() }
                        } else {
                            Button("Index Existing Files") { state.indexExistingFiles() }
                                .disabled(!state.isModelReady || !state.hasDownloadsAccess)
                            Button("Clear Index") {
                                Task {
                                    await state.catalog.clearProfiles()
                                    state.indexStatus = "Index cleared."
                                }
                            }
                        }
                    }
                    if !state.indexStatus.isEmpty {
                        Text(state.indexStatus).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            Section("Updates") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Kondo \(state.updateManager.currentVersionDisplay)")
                            .font(.body)
                        if let lastCheck = state.updateManager.lastUpdateCheckDate {
                            Text("Last checked \(lastCheck, style: .relative) ago")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if !state.updateManager.isConfigured {
                            Text("Updates are enabled when running from Kondo.app")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text("Kondo uses Liquid AI d1-2B on this Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Check for Updates…") {
                        state.updateManager.checkForUpdates()
                    }
                    .disabled(!state.updateManager.canCheckForUpdates)
                }

                Toggle("Automatically check for updates", isOn: Binding(
                    get: { state.updateManager.automaticallyChecksForUpdates },
                    set: { state.updateManager.automaticallyChecksForUpdates = $0 }
                ))
                .disabled(!state.updateManager.isConfigured)

                Toggle("Automatically download and install updates", isOn: Binding(
                    get: { state.updateManager.automaticallyDownloadsUpdates },
                    set: { state.updateManager.automaticallyDownloadsUpdates = $0 }
                ))
                .disabled(!state.updateManager.isConfigured)
            }
        }
    }

    private var categories: some View {
        Form {
            Section {
                Toggle(isOn: $state.config.renameInTagMode) {
                    Text("Allow renaming in Finder Tags mode")
                    Text("Only selected categories can rename generic files like IMG_4821.jpg.")
                }
                .onChange(of: state.config.renameInTagMode) { state.saveConfig() }
            }
            Section("Rename generic files in these categories") {
                ForEach($state.config.categories) { $category in
                    Toggle(isOn: $category.allowRename) {
                        HStack(spacing: 12) {
                            Circle().fill(category.tagColor.color).frame(width: 10, height: 10)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(category.displayName).fontWeight(.medium)
                                Text(category.id == "screenshots"
                                    ? "Use visible text or the main subject. Keep the original name if the capture seems private or unclear."
                                    : category.description)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .accessibilityLabel("Rename generic files in \(category.displayName)")
                    .onChange(of: category.allowRename) { state.saveConfig() }
                }
            }
        }
    }

    private var activity: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Latest file changes").foregroundStyle(.secondary)
                Spacer()
                Button("Undo Last", systemImage: "arrow.uturn.backward") {
                    state.undoLastOperation()
                }
                .disabled(!state.recentOperations.contains { $0.status == "applied" })
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            Divider()
            if state.recentOperations.isEmpty {
                ContentUnavailableView("No changes yet", systemImage: "tray",
                    description: Text("When Kondo organizes a file, you can review and undo the change here."))
            } else {
                List(state.recentOperations) { op in
                    activityRow(op)
                }
                .listStyle(.inset)
            }
            if state.statusMessage != "Ready" {
                Divider()
                feedback.padding(12)
            }
        }
    }

    private func activityRow(_ op: OperationRecord) -> some View {
        let name = URL(fileURLWithPath: op.destPath).lastPathComponent
        let category = state.config.category(for: op.categoryId)
        let undone = op.status == "undone"
        return HStack(spacing: 12) {
            Image(systemName: op.appliedTags.isEmpty ? "folder.fill" : "tag.fill")
                .foregroundStyle(undone ? Color.secondary : category.tagColor.color)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).fontWeight(.medium).strikethrough(undone)
                    .lineLimit(1).truncationMode(.middle).help(op.destPath)
                Text(op.mode == "archive" ? "Archived · Undo restores the original location" :
                    op.appliedTags.isEmpty ? category.displayName : op.appliedTags.joined(separator: ", "))
                    .font(.callout).foregroundStyle(.secondary)
                if op.mode == "archive", !undone {
                    Button("Reveal Archive") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: op.destPath)])
                    }.buttonStyle(.link)
                }
                Text(Date(timeIntervalSince1970: op.createdAt), format: .dateTime.month().day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if undone {
                Text("Undone").foregroundStyle(.secondary)
            } else if op.status == "applied" {
                if op.mode == "archive" {
                    Button("Undo Batch") { state.undoArchiveBatch(source: op.source) }
                        .accessibilityLabel("Undo archive batch containing \(name)")
                }
                Button("Undo") { state.undoOperation(id: op.id) }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Undo changes to \(name)")
            }
        }
        .padding(.vertical, 5)
        .help(Self.decisionSummary(op))
    }

    /// Plain-language reason for a change; internal source IDs stay out of the UI.
    private static func decisionSummary(_ op: OperationRecord) -> String {
        let percent = Int((op.confidence * 100).rounded())
        if op.source == "rule" { return "Sorted by file type" }
        if op.mode == "archive" { return "Archived during a cleanup review (\(percent)% sure)" }
        return "Organized automatically (\(percent)% sure)"
    }
}
