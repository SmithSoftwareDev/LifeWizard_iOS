import SwiftUI
import SwiftData

#if os(iOS)
@MainActor
private final class LifeWizardApplicationServices {
    let modelContainer: ModelContainer
    let taskService: TaskService
    let conversationRepository: SwiftDataConversationRepository
    let reminderService: ReminderService

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        let taskRepository = SwiftDataTaskRepository(context: modelContainer.mainContext)
        taskService = TaskService(repository: taskRepository)
        conversationRepository = SwiftDataConversationRepository(context: modelContainer.mainContext)
        // Retained for the entire app lifetime. Its initializer registers the
        // notification delegate before any SwiftUI view is constructed.
        reminderService = ReminderService(
            repository: SwiftDataReminderRepository(context: modelContainer.mainContext),
            taskRepository: taskRepository,
            notificationCenter: UserNotificationCenterClient()
        )
        taskService.setMutationHandler { [weak reminderService] in
            Task { await reminderService?.reconcile() }
        }
    }
}

@main
struct LifeWizardApp: App {
    private let services: LifeWizardApplicationServices?
    private let startupError: String?

    init() {
        do {
            services = LifeWizardApplicationServices(modelContainer: try TaskModelContainer.make())
            startupError = nil
        } catch {
            services = nil
            startupError = error.localizedDescription
        }
    }

    var body: some Scene {
        WindowGroup {
            if let services {
                ContentView(
                    service: services.taskService,
                    conversationRepository: services.conversationRepository,
                    reminderService: services.reminderService
                )
                .modelContainer(services.modelContainer)
            } else {
                ContentUnavailableView(
                    "Tasks unavailable",
                    systemImage: "externaldrive.badge.exclamationmark",
                    description: Text(startupError ?? "Local task storage could not be opened.")
                )
            }
        }
    }
}
#endif
