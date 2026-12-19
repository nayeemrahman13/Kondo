import KondoCore
import SwiftUI

/// What Kondo's deterministic tier already sees in the user's real folders, shown
/// while the model downloads. Every line is a rule, a filename pattern, or a byte
/// hash, with no model involved, so nothing here can be wrong for lack of setup.
struct ReadyNowPreviewView: View {
    let preview: ReadyNowPreview

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("While setup finishes, Kondo already found")
                .fontWeight(.semibold)
            ForEach(findings, id: \.self) { finding in
                Text(finding)
                    .monospacedDigit()
            }
            ForEach(preview.recognizedExamples) { example in
                Text(example.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var findings: [String] {
        var lines: [String] = []
        if preview.installers > 0 {
            lines.append("\(AppState.count(preview.installers, "installer")) ready to tag now")
        }
        if preview.duplicates > 0 {
            lines.append("\(AppState.count(preview.duplicates, "exact duplicate")) to clean up later")
        }
        if preview.recognizedDocuments > 0 {
            lines.append("\(AppState.count(preview.recognizedDocuments, "named document")) like a résumé or W-2")
        }
        if preview.genericNames > 0 {
            lines.append("\(AppState.count(preview.genericNames, "generically named file")) to rename later")
        }
        return lines
    }
}
