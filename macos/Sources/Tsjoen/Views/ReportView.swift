import SwiftUI

/// Help ▸ Report a Problem: a note about what went wrong, saved with the moment it was asked for.
struct ReportView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("What went wrong?").font(.headline)
            Text("Say what you did and what you expected. The moment itself is already kept: the decks as they were, the last messages, and every move of this set, so it can be played again exactly.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $note)
                .font(.body)
                .focused($typing)
                .frame(minHeight: 120)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
                .accessibilityLabel("What went wrong")
            Text("The report stays on this Mac.").font(.caption).foregroundStyle(.tertiary)
            HStack {
                Button("Show Reports") { model.showReports() }
                Spacer()
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                Button("Save Report") { save() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { typing = true }
    }

    private func save() {
        model.saveReport(note: note)
        close()
    }

    private func close() {
        note = ""
        dismiss()
    }
}
