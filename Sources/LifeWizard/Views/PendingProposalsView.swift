import SwiftUI

struct PendingProposalsView: View {
    @State var review: PendingProposalReview
    let conversationModel: ConversationViewModel

    var body: some View {
        Group {
            if !review.isLoaded {
                ContentUnavailableView("Pending requests unavailable", systemImage: "exclamationmark.triangle",
                    description: Text(review.errorMessage ?? "Loading saved requests…"))
            } else if review.messages.isEmpty {
                ContentUnavailableView("No pending requests", systemImage: "checkmark.circle")
            } else {
                List(review.messages) { message in
                    if let proposal = message.proposal {
                        Section {
                            Text(proposal.sourceText).textSelection(.enabled)
                            ForEach(Array(proposal.operations.enumerated()), id: \.offset) { _, operation in
                                Text(proposal.preview(for: operation))
                            }
                            Button(proposal.requiresDeletionConfirmation ? "Confirm deletion" : "Approve") {
                                review.approve(proposal.id)
                                conversationModel.load()
                            }
                            .tint(proposal.requiresDeletionConfirmation ? .red : .accentColor)
                            Button("Cancel request", role: .cancel) {
                                review.cancel(proposal.id)
                                conversationModel.load()
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Pending Requests")
        .toolbar {
            Button("Reload", systemImage: "arrow.clockwise") { review.load() }
        }
        .task { review.load() }
        .alert("Pending request", isPresented: Binding(
            get: { review.errorMessage != nil && review.isLoaded },
            set: { if !$0 { review.errorMessage = nil } }
        )) { Button("OK", role: .cancel) { review.errorMessage = nil } }
        message: { Text(review.errorMessage ?? "") }
    }
}
