import AppKit
import KondoCore
import SwiftUI

struct FilterIndicatorView: View {
    let label: String
    let quickPicks: [MatchedFile]
    let chipLabels: [String]
    let onSelectFile: ((MatchedFile) -> Void)?
    let onClear: () -> Void
    let onHoverChanged: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var isClearHovered = false
    @State private var hoveredPickID: String?

    init(
        label: String,
        quickPicks: [MatchedFile] = [],
        onSelectFile: ((MatchedFile) -> Void)? = nil,
        onClear: @escaping () -> Void,
        onHoverChanged: @escaping (Bool) -> Void
    ) {
        self.label = label
        let limited = Array(quickPicks.prefix(3))
        self.quickPicks = limited
        self.chipLabels = Self.displayLabels(for: limited)
        self.onSelectFile = onSelectFile
        self.onClear = onClear
        self.onHoverChanged = onHoverChanged
    }

    /// Produces compact chip labels by stripping a shared extension and shared leading name tokens
    /// (e.g. `Nayeem_Rahman_`) so distinguishing terms like company/role stay visible.
    static func displayLabels(for files: [MatchedFile]) -> [String] {
        guard !files.isEmpty else { return [] }
        let extensions = Set(files.map { URL(fileURLWithPath: $0.name).pathExtension.lowercased() })
        let dropExt = files.count >= 2 && extensions.count == 1 && !(extensions.first ?? "").isEmpty
        let bases = files.map { file in
            dropExt ? URL(fileURLWithPath: file.name).deletingPathExtension().lastPathComponent : file.name
        }
        guard bases.count >= 2 else { return bases }

        let tokenLists = bases.map { base in
            base.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " }).map(String.init)
        }
        guard let first = tokenLists.first, first.count >= 3 else { return bases }

        var sharedCount = 0
        for idx in 0..<first.count {
            let candidate = first[idx].lowercased()
            if tokenLists.allSatisfy({ idx < $0.count && $0[idx].lowercased() == candidate }) {
                sharedCount += 1
            } else {
                break
            }
        }
        guard sharedCount >= 2 else { return bases }

        let trimmed: [String] = bases.map { base in
            var remaining = Substring(base)
            for _ in 0..<sharedCount {
                remaining = remaining.drop(while: { $0 != "_" && $0 != "-" && $0 != " " })
                remaining = remaining.drop(while: { $0 == "_" || $0 == "-" || $0 == " " })
            }
            return String(remaining)
        }
        guard trimmed.allSatisfy({ $0.count >= 6 }) else { return bases }
        return trimmed.map { "…\($0)" }
    }

    var body: some View {
        Group {
            if quickPicks.isEmpty {
                headerRow
                    .padding(.leading, 10)
                    .padding(.trailing, 8)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule(style: .continuous))
                    .overlay {
                        Capsule(style: .continuous)
                            .strokeBorder(borderGradient, lineWidth: 0.75)
                    }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    headerRow
                    HStack(spacing: 5) {
                        Text("Top:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(Array(quickPicks.enumerated()), id: \.element.id) { idx, file in
                            Button {
                                onSelectFile?(file)
                            } label: {
                                Text(idx < chipLabels.count ? chipLabels[idx] : file.name)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: 205, alignment: .leading)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(hoveredPickID == file.id ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.07))
                                    )
                            }
                            .buttonStyle(.plain)
                            .onHover { hovering in
                                hoveredPickID = hovering ? file.id : (hoveredPickID == file.id ? nil : hoveredPickID)
                            }
                            .help("Focus \(file.name)")
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(borderGradient, lineWidth: 0.75)
                }
            }
        }
        .fixedSize()
        .opacity(appeared ? 1 : 0)
        .scaleEffect(appeared || reduceMotion ? 1 : 0.95, anchor: .bottom)
        .offset(y: appeared || reduceMotion ? 0 : 5)
        .onHover { hovering in
            onHoverChanged(hovering)
        }
        .onAppear {
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.14)) {
                    appeared = true
                }
            } else {
                withAnimation(.spring(response: 0.22, dampingFraction: 1.0)) {
                    appeared = true
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            KondoIcon(size: 18)

            (
                Text(quickPicks.isEmpty ? "Showing " : "Suggested ")
                    .foregroundStyle(.secondary)
                + Text(label)
                    .foregroundStyle(.primary)
                    .fontWeight(.semibold)
            )
            .font(.callout)
            .lineLimit(1)

            Rectangle()
                .fill(Color.primary.opacity(0.16))
                .frame(width: 1, height: 12)

            Button(action: onClear) {
                Text(quickPicks.isEmpty ? "Clear" : "Dismiss")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(isClearHovered ? .primary : .secondary)
                    .padding(.horizontal, 7)
                    .frame(minHeight: 24)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isClearHovered ? Color.primary.opacity(0.09) : Color.clear)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(quickPicks.isEmpty ? "Clear filter and show all files" : "Dismiss suggestions")
            .onHover { hovering in
                isClearHovered = hovering
            }
            .help(quickPicks.isEmpty ? "Show all files" : "Dismiss suggestions")
        }
    }

    private var borderGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(0.32),
                Color.primary.opacity(0.12),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}
