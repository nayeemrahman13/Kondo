import AppKit
import KondoCore
import SwiftUI

struct ActionControls: View {
    @Bindable var state: AppState

    var body: some View {
        Form {
            Section {
                Text("Kondo flags files across your working set that need action (unpaid bills, unsigned contracts, open deadlines), are ready to expense, or are relevant for taxes. Mark items done to hide them unless the file is edited.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Refresh") {
                        Task { await state.refreshActionItems() }
                    }
                    if state.indexing == nil {
                        Button("Index Existing Files") { state.indexExistingFiles() }
                            .disabled(!state.isModelReady || !state.hasDownloadsAccess)
                    } else if let task = state.indexing {
                        ProgressView().controlSize(.small)
                        Button("Stop") { task.cancel() }
                    }
                    if !state.dismissedActionKeys.isEmpty {
                        Spacer()
                        Button("Restore Dismissed (\(state.dismissedActionKeys.count))") {
                            state.resetDismissedActionItems()
                        }
                    }
                }
                if !state.indexStatus.isEmpty {
                    Text(state.indexStatus).font(.callout).foregroundStyle(.secondary)
                }
            }

            if state.actionItems.isEmpty {
                Section("Items") {
                    Text("No active action or obligation items found in your indexed working set.")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(ActionObligation.allCases) { obligation in
                    let group = state.actionItems.filter { $0.action == obligation }
                    if !group.isEmpty {
                        Section {
                            ForEach(group) { item in
                                actionRow(item)
                            }
                        } header: {
                            Label(obligation.displayName, systemImage: obligation.symbol)
                        } footer: {
                            Text(obligation.subtitle)
                        }
                    }
                }
            }
        }
        .task { await state.refreshActionItems() }
    }

    private func actionRow(_ item: ActionItem) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.file.id))
                .resizable()
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.file.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.file.id)
                Text("\(item.file.url.deletingLastPathComponent().lastPathComponent) · \(item.file.modified.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let paid = paymentState(for: item.file.profile) {
                let label = paid ? "Paid" : "Payment unclear"
                let pillColor: Color = paid ? .green : .orange
                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(pillColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(pillColor.opacity(0.14), in: Capsule(style: .continuous))
            }
            Button("Reveal") {
                NSWorkspace.shared.activateFileViewerSelecting([item.file.url])
            }
            .buttonStyle(.link)
            Button("Open") {
                NSWorkspace.shared.open(item.file.url)
            }
            .buttonStyle(.link)
            Button("Mark Done") {
                state.dismissActionItem(item)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    /// Paid vs. payment-unclear for receipts: the distinction that decides whether this
    /// row means "expense it" or "pay it".
    private func paymentState(for profile: DocumentProfile?) -> Bool? {
        guard let profile,
              let probability = profile.paymentProbability,
              profile.type == .receipt || profile.category == "receipts" else { return nil }
        return probability >= 0.7
    }
}
