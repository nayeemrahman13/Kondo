import AppKit
import KondoCore
import SwiftUI

struct WorkspaceControls: View {
    @Bindable var state: AppState

    var body: some View {
        Form {
            Section {
                Text("Search and upload matching use one local index across these folders. Files stay where they are. Only your primary Downloads folder uses automatic organization rules.")
                    .fixedSize(horizontal: false, vertical: true)
                LabeledContent("Primary folder", value: state.config.watchDirectoryURL.path)
                Toggle("Include Desktop screenshots and files", isOn: preference(\.includeDesktop))
                Toggle("Include Downloads for AirDrop arrivals", isOn: preference(\.includeAirDropDownloads))
                Text("macOS normally saves AirDrop arrivals in ~/Downloads. If you save them elsewhere, add that folder below.")
                    .font(.callout).foregroundStyle(.secondary)
            } header: {
                Text("Capture surfaces")
            }
            Section("Working folders") {
                ForEach(state.config.workspaceSettings.workingFolderPaths, id: \.self) { path in
                    HStack {
                        Text(path).lineLimit(1).truncationMode(.middle).help(path)
                        Spacer()
                        Button("Remove") {
                            state.config.workspaceSettings.workingFolderPaths.removeAll { $0 == path }
                            state.saveConfig()
                        }.accessibilityLabel("Remove \(path) from working set")
                    }
                }
                Button("Add Working Folder…") { chooseFolders() }
                Text("Includes files at the folder's top level and one level below. Hidden files, symlinks, and package contents are excluded.")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(state.unavailableCapturePaths, id: \.self) { path in
                    Label("Cannot read \(path). Check Files & Folders permissions.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                }
                Button("Check Folder Access") { state.saveConfig() }
            }
            Section("Existing files") {
                Text("New or edited captures are indexed automatically. Include older documents with Index Existing Files.")
                HStack {
                    Button("Index Existing Files") { state.indexExistingFiles() }
                        .disabled(!state.isModelReady || state.indexing != nil)
                    if let task = state.indexing {
                        ProgressView().controlSize(.small)
                        Button("Stop") { task.cancel() }
                    }
                }
                if !state.indexStatus.isEmpty { Text(state.indexStatus).foregroundStyle(.secondary) }
            }
        }
        .disabled(state.isArchiving)
    }

    private func preference(_ keyPath: WritableKeyPath<WorkspaceSettings, Bool>) -> Binding<Bool> {
        Binding(get: { state.config.workspaceSettings[keyPath: keyPath] }, set: {
            state.config.workspaceSettings[keyPath: keyPath] = $0
            state.saveConfig()
        })
    }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Include Folder"
        panel.begin { response in
            guard response == .OK else { return }
            var paths = state.config.workspaceSettings.workingFolderPaths
            for url in panel.urls where !paths.contains(url.standardizedFileURL.path) {
                paths.append(url.standardizedFileURL.path)
            }
            state.config.workspaceSettings.workingFolderPaths = paths
            state.saveConfig()
        }
    }
}

struct LifecycleControls: View {
    @Bindable var state: AppState
    @State private var confirmingArchive = false

    var body: some View {
        Form {
            Section {
                Toggle("Suggest archive batches daily", isOn: Binding(
                    get: { state.config.workspaceSettings.lifecycleEnabled },
                    set: {
                        state.config.workspaceSettings.lifecycleEnabled = $0
                        state.saveConfig()
                    }
                ))
                Text("On-device checks look for old one-time installers or exports, exact duplicates and newer revisions across your working set, expired passes or coupons, and ephemeral screenshots older than 48 hours. Checks cover up to 20 files at a time while Kondo is running. Nothing is moved without your approval.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("Review Now") { state.reviewLifecycle() }
                        .disabled(!state.config.workspaceSettings.lifecycleEnabled || !state.isModelReady
                                  || state.lifecycleTask != nil || state.isArchiving)
                    if let task = state.lifecycleTask {
                        ProgressView().controlSize(.small)
                        Button("Stop") { task.cancel() }
                    }
                }
                if !state.lifecycleStatus.isEmpty {
                    Text(state.lifecycleStatus).foregroundStyle(.secondary)
                }
            } header: {
                Text("Review, never auto-delete")
            }
            if state.lifecycleProposals.isEmpty {
                Section("Archive suggestions") {
                    Text("No suggestions to review.").foregroundStyle(.secondary)
                }
            } else {
                ForEach(Self.reasonOrder, id: \.self) { reason in
                    let group = state.lifecycleProposals.filter { $0.reason == reason }
                    if !group.isEmpty {
                        let groupIDs = Set(group.map(\.id))
                        let allSelected = groupIDs.isSubset(of: state.lifecycleSelection)
                        Section {
                            ForEach(group) { proposal in
                                proposalRow(proposal)
                            }
                        } header: {
                            HStack {
                                Text("\(Self.reasonTitle(reason)) (\(group.count))")
                                Spacer()
                                Button(allSelected ? "Deselect" : "Select All") {
                                    if allSelected {
                                        state.lifecycleSelection.subtract(groupIDs)
                                    } else {
                                        state.lifecycleSelection.formUnion(groupIDs)
                                    }
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                        }
                        .disabled(state.isArchiving)
                    }
                }
                Section {
                    Button("Archive Selected (\(state.lifecycleSelection.count))…") { confirmingArchive = true }
                        .disabled(state.lifecycleSelection.isEmpty || state.isArchiving || state.lifecycleTask != nil)
                    Text("Moves selected files into .Kondo Archive beside each original, grouped by batch. No files are deleted. Reveal archives or undo each move in Activity.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .disabled(state.isArchiving)
            }
        }
        .confirmationDialog("Archive \(AppState.count(state.lifecycleSelection.count, "selected file"))?", isPresented: $confirmingArchive) {
            Button("Archive Selected Files") { state.archiveSelectedProposals() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Files will move out of your active working set. You can restore their original locations from Activity.")
        }
    }

    private static let reasonOrder: [LifecycleReason] = [
        .duplicate, .expired, .superseded, .ephemeralScreenshot, .oneTime,
    ]

    private static func reasonTitle(_ reason: LifecycleReason) -> String {
        switch reason {
        case .duplicate: "Exact Duplicates"
        case .expired: "Expired Passes & Coupons"
        case .superseded: "Superseded Revisions"
        case .ephemeralScreenshot: "Ephemeral Screenshots"
        case .oneTime: "One-Time Installers & Exports"
        }
    }

    private func proposalRow(_ proposal: LifecycleProposal) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: Binding(
                get: { state.lifecycleSelection.contains(proposal.id) },
                set: {
                    if $0 { state.lifecycleSelection.insert(proposal.id) }
                    else { state.lifecycleSelection.remove(proposal.id) }
                }
            )) {
                Text(proposal.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Text(proposal.reason.rawValue).font(.callout).foregroundStyle(.secondary)
            }
            .toggleStyle(.checkbox)
            Text(proposal.url.deletingLastPathComponent().path)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if let newer = proposal.replacementURL {
                Text("\(proposal.reason == .duplicate ? "Duplicate of" : "Replacement"): \(newer.lastPathComponent)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([proposal.url]) }
                Button("Keep") {
                    state.lifecycleSelection.remove(proposal.id)
                    state.lifecycleProposals.removeAll { $0.id == proposal.id }
                }
            }.buttonStyle(.link)
        }
    }
}
