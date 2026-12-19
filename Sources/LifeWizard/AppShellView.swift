import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The primary surface is deliberately small: conversation for everyday use,
/// with less-frequent task-management tools collected under Settings.
enum ConversationSecondaryPresentation: Equatable {
    case priorities
    case tasks
    case settings
}

/// This state drives sheets over the durable conversation surface; it does not
/// select a replacement root view or carry task identity.
struct ConversationFirstNavigation: Equatable {
    private(set) var secondaryPresentation: ConversationSecondaryPresentation?

    mutating func present(_ presentation: ConversationSecondaryPresentation) {
        secondaryPresentation = presentation
    }

    mutating func dismiss(_ presentation: ConversationSecondaryPresentation) {
        guard secondaryPresentation == presentation else { return }
        secondaryPresentation = nil
    }
}

struct ContentView: View {
    @AppStorage("LifeWizard.localConversationEnabled") private var localConversationEnabled = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var conversationModel: ConversationViewModel
    private let service: TaskService
    private let conversationRepository: any ConversationRepository
    private let reminderService: ReminderService
    @State private var recommendationLoop: OneActionLoop
    @State private var navigation = ConversationFirstNavigation()

    init(
        service: TaskService,
        conversationRepository: any ConversationRepository,
        reminderService: ReminderService
    ) {
        self.service = service
        self.conversationRepository = conversationRepository
        self.reminderService = reminderService
        let loop = OneActionLoop(taskService: service, conversationRepository: conversationRepository)
        _recommendationLoop = State(initialValue: loop)
        _conversationModel = State(initialValue: ConversationViewModel(
            service: ConversationService(
                taskService: service,
                repository: conversationRepository,
                reminderService: reminderService,
                submissionPolicy: .routineOnSubmission,
                recommendationLoop: loop
            ),
            intentProvider: AppleFoundationModelsIntentProvider(),
            localResponder: LocalModelTestController.shared
        ))
    }

    var body: some View {
        ConversationView(
            viewModel: conversationModel,
            taskService: service,
            conversationRepository: conversationRepository,
            reminderService: reminderService,
            recommendationLoop: recommendationLoop,
            showPriorities: { navigation.present(.priorities) },
            showTasks: { navigation.present(.tasks) },
            showSettings: {
                guard navigation.secondaryPresentation == nil else { return }
                navigation.present(.settings)
            }
        )
        #if os(iOS)
        .sheet(isPresented: presentationBinding(.priorities)) {
            TodayPrioritiesView(actionLoop: recommendationLoop, taskService: service, reminderService: reminderService)
        }
        #endif
        .sheet(isPresented: presentationBinding(.tasks)) {
            TaskListView(service: service, reminderService: reminderService)
        }
        .sheet(isPresented: presentationBinding(.settings)) {
            SettingsView(
                conversationModel: conversationModel,
                taskService: service,
                reminderService: reminderService,
                openConversation: { navigation.dismiss(.settings) },
                conversationRepository: conversationRepository
            )
        }
        .task {
            conversationModel.load()
            #if os(iOS)
            if localConversationEnabled, scenePhase == .active { LocalModelTestController.shared.load() }
            #endif
            await reminderService.reconcile()
        }
        .onReceive(NotificationCenter.default.publisher(for: .lifeWizardSessionDidChange)) { _ in
            conversationModel.refreshForExternalChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .lifeWizardTasksDidChange)) { _ in
            conversationModel.refreshForExternalChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
            Task { await reminderService.reconcile() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            Task { await reminderService.reconcile() }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            LocalModelTestController.shared.cancel()
        }
        #endif
        .onChange(of: localConversationEnabled) { _, enabled in
            #if os(iOS)
            if enabled, scenePhase == .active { LocalModelTestController.shared.load() }
            if !enabled { LocalModelTestController.shared.cancel() }
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                conversationModel.refreshForExternalChange()
                #if os(iOS)
                if localConversationEnabled { LocalModelTestController.shared.load() }
                #endif
                Task { await reminderService.reconcile() }
            } else {
                if phase == .background { LocalModelTestController.shared.cancel() }
                conversationModel.cancelRestart()
                conversationModel.cancelInference()
            }
        }
        .alert(
            "LifeWizard error",
            isPresented: Binding(
                get: { conversationModel.errorMessage != nil },
                set: { if !$0 { conversationModel.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { conversationModel.errorMessage = nil }
        } message: {
            Text(conversationModel.errorMessage ?? "Unknown error")
        }
    }

    private func presentationBinding(_ presentation: ConversationSecondaryPresentation) -> Binding<Bool> {
        Binding(
            get: { navigation.secondaryPresentation == presentation },
            set: { isPresented in
                if isPresented {
                    navigation.present(presentation)
                } else {
                    navigation.dismiss(presentation)
                }
            }
        )
    }
}
