// swift-tools-version: 6.0

import PackageDescription
import Foundation

// Package manifests run on the HOST. A Linux-hosted xtool iOS build must not
// accidentally select the portable-only target and omit the actual application.
// This opt-in is set only by the reviewed unsigned cross-compile command; normal
// Linux tests and native Apple builds retain their original source matrices.
let appleCrossCompile = ProcessInfo.processInfo.environment["LIFEWIZARD_APPLE_CROSS_COMPILE"]
if let appleCrossCompile, appleCrossCompile != "1" {
    fatalError("LIFEWIZARD_APPLE_CROSS_COMPILE must be absent or exactly 1")
}
#if os(Linux)
let usePortableLinuxTarget = appleCrossCompile == nil
#else
let usePortableLinuxTarget = false
#endif

// MLX is an Apple-only runtime dependency. It remains resolved on Linux so
// Package.resolved stays authoritative, while the Foundation-only target does
// not compile or link MLX products there.
let packageDependencies: [Package.Dependency] = [
    .package(url: "https://github.com/ml-explore/mlx-swift-lm.git", exact: "3.31.4"),
    // Used only to load a tokenizer from an already verified local directory.
    .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.1.6"),
]
let lifeWizardDependencies: [Target.Dependency] = usePortableLinuxTarget ? [] : [
    .product(name: "MLXLLM", package: "mlx-swift-lm"),
    .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
    .product(name: "Tokenizers", package: "swift-transformers"),
]

// On Debian, compile real Foundation-only application source files rather than
// trying to link unavailable SwiftUI/SwiftData frameworks. Keep the complete
// original iOS/macOS target and test suite on Apple build hosts.
let appTargets: [Target]
if usePortableLinuxTarget {
appTargets = [
    .target(
        name: "LifeWizard",
        path: "Sources/LifeWizard",
        exclude: [
            "AppShellView.swift", "ContentView.swift", "LifeWizardApp.swift",
            "Services/TaskListViewModel.swift",
            "Services/UserNotificationCenterClient.swift",
            "Services/LocalMLXInferenceService.swift",
            "Persistence/SwiftDataTaskRepository.swift",
            "Views/BulkTaskEntryView.swift",
            "Views/ConversationView.swift",
            "Views/DailyScriptureView.swift",
            "Views/InboxReviewView.swift",
            "Views/SettingsView.swift",
            "Views/PendingProposalsView.swift",
            "Views/OrganizeView.swift",
            "Views/ReminderSettingsView.swift",
            "Views/ScriptureLibraryView.swift",
            "Views/TaskEditorView.swift",
            "Views/TaskRow.swift",
            "Views/TodayView.swift",
            "Views/TaskConversationView.swift",
            "Views/TodayPrioritiesView.swift",
            "Views/ScriptureSharing.swift",
            "Views/ConversationArchiveView.swift",
            "Views/TaskConversationArchiveView.swift",
            "Views/ModelsView.swift",
        ],
        sources: [
            "Models/LifeTask.swift",
            "Models/ReminderModels.swift",
            "Models/ConversationModels.swift",
            "Models/ScriptureModels.swift",
            "Models/TaskConversationModels.swift",
            "Models/LocalModelModels.swift",
            "Persistence/RepositoryProtocols.swift",
            "Services/ConversationService.swift",
            "Services/ConversationComposer.swift",
            "Services/MainSubmissionRecovery.swift",
            "Services/ConversationHistory.swift",
            "Services/ConversationHistoryPaging.swift",
            "Services/ConversationScrollFollowPolicy.swift",
            "Services/DeviceIntentBridge.swift",
            "Services/AppleFoundationModelsIntentProvider.swift",
            "Services/InboxTriagePlanner.swift",
            "Services/KJVScriptureService.swift",
            "Services/LocalNotificationService.swift",
            "Services/LocalModelController.swift",
            "Services/LocalModelStorage.swift",
            "Services/TaskConversationStore.swift",
            "Services/StabilizationPresentation.swift",
            "Services/TaskOrdering.swift",
            "Services/PlanningOrder.swift",
            "Services/DayPlanningOverlay.swift",
            "Services/ContextualStatus.swift",
            "Services/DeadlineEvidence.swift",
            "Services/TaskSplitPreview.swift",
            "Services/TaskGraph.swift",
            "Services/NextActionSelector.swift",
            "Services/OfflineTaskInterpreter.swift",
            "Services/OneActionLoop.swift",
            "Services/OrganizationReview.swift",
            "Services/TaskInputParser.swift",
            "Services/RecurrenceEngine.swift",
            "Services/StrictTaskCaptureParser.swift",
            "Services/TaskSearch.swift",
            "Services/TaskService.swift",
            "Services/TodayPlanner.swift",
            "Views/InboxReviewPresentation.swift",
        ],
        resources: [.process("Resources")]
    ),
    .testTarget(
        name: "LifeWizardTests",
        dependencies: ["LifeWizard"],
        path: "Tests/LifeWizardTests",
        exclude: [
            "GuidedInboxControlsTests.swift",
            "GuidedInboxTriageTests.swift",
            "InboxTriageTests.swift",
            "D1DiskBackedIntegrationTests.swift",
            "AppleRecoveryIntegrationTests.swift",
            "LifeWizardTests.swift",
            "NavigationArchitectureTests.swift",
            "PostAstraIntegrityTests.swift",
            "RecurrenceIntegrityTests.swift",
            "TerminalApprovalTests.swift",
        ],
        sources: [
            "InboxReviewPresentationTests.swift",
            "LinuxCoreTests.swift",
            "OneActionLoopTests.swift",
            "PortableReminderRegressionTests.swift",
            "PortableScriptureTests.swift",
            "PortableServiceRegressionTests.swift",
            "IntentIntegrationTests.swift",
            "ChatAuthorityRegressionTests.swift",
            "LocalModelStorageTests.swift",
            "LocalModelLifecycleTests.swift",
            "OfflineHardeningTests.swift",
            "ContextualPlanningTests.swift",
            "DayPlanningTests.swift",
            "ContextualStatusTests.swift",
            "DeadlineEvidenceTests.swift",
            "TaskSplitPreviewTests.swift",
            "PlanningHardeningTests.swift",
            "FrozenTaskGraph.swift",
            "GraphAuditTests.swift",
            "HistoryAuditTests.swift",
            "ConversationScrollFollowPolicyTests.swift",
            "AuthorityAuditTests.swift",
            "AdversarialVerificationTests.swift",
            "LW033IndependentTests.swift",
            "ApprovalWriteBoundaryTests.swift",
            "ReadinessStatusTests.swift",
            "MainSubmissionRecoveryTests.swift",
            "ComposerReadinessTests.swift",
            "P0RecoveryRebuildTests.swift",
            "IndependentP0AuditTests.swift",
            "PreparationOriginAuditTests.swift",
            "IsolatedReceiptTestSupport.swift",
            "TaskConversationStoreTests.swift",
            "StabilizationServiceTests.swift",
        ]
    ),
]
} else {
appTargets = [
    .target(
        name: "LifeWizard",
        dependencies: lifeWizardDependencies,
        resources: [.process("Resources")]
    ),
    .testTarget(name: "LifeWizardTests", dependencies: ["LifeWizard"]),
]
}

let package = Package(
    name: "LifeWizard",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // The original xtool iOS app still has exactly one library product.
        .library(name: "LifeWizard", targets: ["LifeWizard"]),
    ],
    dependencies: packageDependencies,
    targets: appTargets
)
