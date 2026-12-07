import AppKit
import KondoCore
import SwiftUI

struct FloatingShelfView: View {
    let prediction: UploadPrediction
    let onSelectFile: (MatchedFile) -> Void
    let onFilterTag: (String) -> Void
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    private var displayedFiles: [MatchedFile] {
        Array(prediction.matchedFiles.prefix(5))
    }

    private var headerTitle: String {
        prediction.tags.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow

            Divider()
                .opacity(0.45)

            if displayedFiles.isEmpty {
                emptyRow
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(displayedFiles) { file in
                        ShelfFileRow(file: file) {
                            onSelectFile(file)
                        }
                    }
                }
                .padding(6)
            }
        }
        .frame(width: 380)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.28),
                            Color.primary.opacity(0.10),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .opacity(appeared ? 1 : 0)
        .scaleEffect(appeared || reduceMotion ? 1 : 0.96, anchor: .bottom)
        .offset(y: appeared || reduceMotion ? 0 : 4)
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
            kondoMiniIcon

            Text(headerTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .tracking(-0.1)
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if let primaryTag = prediction.tags.first {
                ShelfPillButton(title: "Filter tag") {
                    onFilterTag(primaryTag)
                }
                .help("Filter dialog by tag:\(primaryTag)")
            }

            ShelfCloseButton(action: onDismiss)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var emptyRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text("No tagged files in Downloads yet — click Filter tag to search.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private var kondoMiniIcon: some View {
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
           let iconImage = NSImage(contentsOf: iconURL) {
            Image(nsImage: iconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 18, height: 18)
        } else if let appIcon = NSApp.applicationIconImage {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .frame(width: 18, height: 18)
        } else {
            Image(systemName: "sun.horizon.fill")
                .font(.system(size: 13))
                .foregroundStyle(.tint)
        }
    }
}

private struct ShelfFileRow: View {
    let file: MatchedFile
    let action: () -> Void

    @State private var isHovered = false
    @State private var isPressed = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: file.path))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 18, height: 18)

                Text(file.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 10)

                Text(Self.relativeDateString(from: file.modifiedTimestamp))
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(TactilePressButtonStyle(isPressed: $isPressed))
        .scaleEffect(isPressed ? 0.98 : 1.0)
        .animation(.easeOut(duration: 0.12), value: isPressed)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    private static func relativeDateString(from timestamp: Double) -> String {
        guard timestamp > 0 else { return "" }
        let delta = max(0, Date().timeIntervalSince1970 - timestamp)
        if delta < 60 { return "Just now" }
        if delta < 3600 { return "\(Int(delta / 60))m ago" }
        if delta < 86_400 { return "\(Int(delta / 3600))h ago" }
        let days = Int(delta / 86_400)
        if days == 1 { return "Yesterday" }
        if days < 30 { return "\(days)d ago" }
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }
}

private struct ShelfPillButton: View {
    let title: String
    let action: () -> Void

    @State private var isHovered = false
    @State private var isPressed = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(isHovered ? 0.13 : 0.08))
                )
        }
        .buttonStyle(TactilePressButtonStyle(isPressed: $isPressed))
        .scaleEffect(isPressed ? 0.97 : 1.0)
        .animation(.easeOut(duration: 0.12), value: isPressed)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct ShelfCloseButton: View {
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(
                    Circle()
                        .fill(isHovered ? Color.primary.opacity(0.10) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help("Dismiss")
    }
}

private struct TactilePressButtonStyle: ButtonStyle {
    @Binding var isPressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, newValue in
                isPressed = newValue
            }
    }
}
