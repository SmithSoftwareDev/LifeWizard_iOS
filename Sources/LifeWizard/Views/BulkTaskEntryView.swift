import SwiftUI

struct BulkTaskEntryView: View {
    @Environment(\.dismiss) private var dismiss

    private let onSave: ([TaskDraft]) -> TaskBatchSaveResult?
    private let parser = TaskInputParser()

    @State private var input = ""
    @State private var drafts: [TaskDraft] = []
    @State private var parseError: String?
    @State private var saveSummary: String?
    @State private var reviewedInput: String?

    init(onSave: @escaping ([TaskDraft]) -> TaskBatchSaveResult?) {
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Add several tasks") {
                    TextEditor(text: $input)
                        .frame(minHeight: 120)
                        .accessibilityLabel("Tasks to add")
                        .onChange(of: input) { _, _ in
                            invalidateReview()
                        }
                    Text("Separate tasks with commas, semicolons, or new lines. Review them before saving.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Review tasks") {
                        reviewInput()
                    }
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let parseError {
                    Section {
                        Text(parseError)
                            .foregroundStyle(.red)
                    }
                }

                if !drafts.isEmpty {
                    Section("Review \(drafts.count) task\(drafts.count == 1 ? "" : "s")") {
                        ForEach(drafts) { draft in
                            Text(draft.title)
                        }
                    }
                    Section {
                        Button("Save reviewed tasks") {
                            saveDrafts()
                        }
                    }
                }

                if let saveSummary {
                    Section {
                        Text(saveSummary)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Add Multiple Tasks")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func reviewInput() {
        do {
            drafts = try parser.parse(input)
            parseError = nil
            saveSummary = nil
            reviewedInput = input
        } catch {
            drafts = []
            parseError = error.localizedDescription
            reviewedInput = nil
        }
    }

    private func saveDrafts() {
        guard reviewedInput == input else {
            invalidateReview()
            parseError = "Review the edited input before saving."
            return
        }
        guard let result = onSave(drafts) else { return }
        let created = result.created.count
        let skipped = result.skippedDuplicateTitles.count
        if skipped == 0 {
            saveSummary = "Saved \(created) task\(created == 1 ? "" : "s")."
        } else {
            saveSummary = "Saved \(created). Skipped \(skipped) existing open task\(skipped == 1 ? "" : "s")."
        }
        drafts = []
        reviewedInput = nil
    }

    private func invalidateReview() {
        drafts = []
        reviewedInput = nil
        saveSummary = nil
        parseError = nil
    }
}
