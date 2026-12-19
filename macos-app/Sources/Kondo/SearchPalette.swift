import KondoCore
import Quartz
import SwiftUI

struct SearchPalette: View {
    @Bindable var model: SearchModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search \(model.root.lastPathComponent)", text: $model.query)
                    .textFieldStyle(.plain)
                    .focused($focused)
                if model.loading || model.refining {
                    ProgressView().controlSize(.small).accessibilityLabel("Finding files")
                }
                if !model.query.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") {
                        model.query = ""
                        focused = true
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .font(.title2)
            .padding(.horizontal, 20)
            .frame(height: 62)
            Divider()
            if model.previewing, let file = model.selected {
                FilePreview(url: file.url).id(file.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.results.isEmpty {
                ContentUnavailableView(model.loading || model.refining ? "Searching…" : "No files found",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text(model.loading || model.refining ? model.root.lastPathComponent : "Try a filename, Finder tag, or “PDFs last month”."))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            if model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !model.attentionFiles.isEmpty {
                                sectionHeader("Needs Attention")
                                ForEach(model.attentionFiles) { file in
                                    row(file).id(file.id)
                                }
                                if !model.recentFiles.isEmpty {
                                    sectionHeader("Recent Files")
                                        .padding(.top, 6)
                                    ForEach(model.recentFiles) { file in
                                        row(file).id(file.id)
                                    }
                                }
                            } else {
                                ForEach(model.results) { file in
                                    row(file).id(file.id)
                                }
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: model.selection) {
                        if let selection = model.selection { proxy.scrollTo(selection) }
                    }
                }
            }
            Divider()
            HStack(spacing: 16) {
                Text(model.message ?? (model.previewing ? model.selected?.name ?? "" :
                    model.query.isEmpty ? "Recent files" : "Matches"))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Group {
                    if let selected = model.selected, model.activeAttentionObligation(for: selected) != nil {
                        Button("⌘D  Done") { model.markSelectedDone() }
                    }
                    Button(model.previewing ? "Esc  Back" : model.navigating || model.query.isEmpty ? "Space  Preview" : "⌘Y  Preview") { model.preview() }
                    Button("⌘↩  Show in Finder") { model.open(reveal: true) }
                    Button("↩  Open") { model.open(reveal: false) }
                }
                .disabled(model.selected == nil)
                .buttonStyle(.borderless)
                .fixedSize()
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .frame(height: 42)
        }
        .frame(width: 640, height: 438)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.primary.opacity(0.12)))
        .onAppear {
            focused = true
            model.refresh()
        }
        .onDisappear { model.stop() }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
    }

    private func row(_ file: CatalogFile) -> some View {
        let selected = model.selection == file.id
        let attention = model.activeAttentionObligation(for: file)
        return HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: file.id))
                .resizable().frame(width: 30, height: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).font(.body.weight(.medium)).truncationMode(.middle)
                let folder = file.url.deletingLastPathComponent().lastPathComponent
                let type = file.profile?.type?.displayName
                let pillLabel = attention?.displayName
                let actionLabels = (file.profile?.actions.map(\.displayName) ?? []).filter { $0 != pillLabel }
                let extraTags = file.tags.filter { $0 != type && $0 != pillLabel && !actionLabels.contains($0) }
                let details = [folder] + [type].compactMap { $0 } + actionLabels + extraTags
                Text(details.joined(separator: " · "))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if let paid = paymentState(for: file.profile) {
                let label = paid ? "Paid" : "Payment unclear"
                let pillColor: Color = paid ? .green : .orange
                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(pillColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(pillColor.opacity(0.14), in: Capsule(style: .continuous))
            }
            if let attention {
                let badgeColor: Color = attention == .needsAction ? .orange : .green
                Text(attention.displayName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(badgeColor.opacity(0.14), in: Capsule(style: .continuous))
            }
            Text(file.modified, style: .date).font(.callout).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 50)
        .background(selected ? Color.accentColor.opacity(0.17) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.selection = file.id; model.open(reveal: false) }
        .onTapGesture { model.selection = file.id; model.navigating = true; focused = true }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { model.selection = file.id; model.open(reveal: false) }
    }

    /// Paid vs. payment-unclear for receipts, the one file family where that distinction
    /// decides what the user does next (expense report vs. pay the bill). Computed on
    /// every receipt today; `nil` for everything else.
    private func paymentState(for profile: DocumentProfile?) -> Bool? {
        guard let profile,
              let probability = profile.paymentProbability,
              profile.type == .receipt || profile.category == "receipts" else { return nil }
        return probability >= 0.7
    }
}

private struct FilePreview: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> NSView {
        guard FileManager.default.fileExists(atPath: url.path),
              let view = QLPreviewView(frame: .zero, style: .normal) else {
            return NSHostingView(rootView: ContentUnavailableView("Preview unavailable",
                systemImage: "doc", description: Text("Press Esc to return to search.")))
        }
        view.previewItem = url as NSURL
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
    static func dismantleNSView(_ nsView: NSView, coordinator: ()) { (nsView as? QLPreviewView)?.close() }
}
