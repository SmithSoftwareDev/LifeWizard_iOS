#if os(iOS)
import SwiftUI

/// Full retained history is intentionally an on-demand utility. The primary
/// conversation reads a bounded recent window so older messages cannot slow
/// normal launch or scroll performance.
struct ConversationArchiveView: View {
    let repository: any ConversationRepository
    @State private var messages: [ConversationMessage] = []
    @State private var error: String?

    var body: some View {
        Group {
            if let error {
                ContentUnavailableView("Conversation archive unavailable", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if messages.isEmpty {
                ContentUnavailableView("No archived messages", systemImage: "archivebox")
            } else {
                List(messages) { message in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(message.role == .user ? "You" : "LifeWizard")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TaskConversationCopyText(content: message.content, rendersMarkdown: message.rendersMarkdown)
                    }
                }
            }
        }
        .navigationTitle("Conversation History")
        .task {
            do { messages = try repository.fetchMessages() }
            catch { self.error = error.localizedDescription }
        }
    }
}
#endif