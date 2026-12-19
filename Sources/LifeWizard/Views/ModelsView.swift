import SwiftUI
#if os(iOS)
import UIKit
#endif

/// On-device model selection and loading. The fixed test prompt is separate
/// from the opt-in conversation setting.
struct ModelsView: View {
    @AppStorage("LifeWizard.localConversationEnabled") private var localConversationEnabled = false
    @AppStorage("LifeWizard.onDeviceInterpretationEnabled") private var aiEnabled = false
    #if os(iOS)
    @State private var controller = LocalModelTestController.shared
    @State private var confirmsDownloadDeletion = false
    @State private var confirmsRepair = false
    @State private var repairSelection: LocalModelRepairTarget?
    #endif

    var body: some View {
        List {
            Section("Task interpretation") {
                Label("Deterministic offline interpretation", systemImage: "checkmark.circle")
                Text("Understands supported task requests and checks which changes need confirmation.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Apple Intelligence for task questions", isOn: $aiEnabled)
                Text(AppleFoundationModelsIntentProvider.isAvailable
                     ? "Optional system-managed interpretation for read-only task questions. Off until you turn it on."
                     : "Apple Intelligence is unavailable on this device. Offline interpretation and local models are independent.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            #if os(iOS)
            Section("Local conversations") {
                Picker("Model", selection: Binding(get: { controller.descriptor }, set: { selected in
                    controller.select(selected, preload: localConversationEnabled)
                })) {
                    ForEach(LocalModelDescriptor.available) { model in
                        Text(model.displayName).tag(model)
                    }
                }
                .disabled(!controller.canSelect)
                Toggle("Use local model for conversations", isOn: $localConversationEnabled)
                if !controller.descriptor.downloadApproved { Text(LocalModelValidationError.unreviewedSource.localizedDescription).font(.footnote) }
                stateRow
                if let diagnostic = controller.loadDiagnostic {
                    Text(diagnostic).font(.footnote)
                }
                Link("Model source and attribution", destination: controller.attributionURL)
                Text("Download each model separately. The selected model loads automatically when local conversations are enabled. Models stay on this device and are excluded from backup. Unload turns off local conversations.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Selected model") {
                if canCheckFiles {
                    Button("Check local files") { controller.refresh() }
                        .disabled(controller.isBusy)
                }
                if let target = controller.repairTarget {
                    Button("Repair model download") {
                        repairSelection = target
                        confirmsRepair = true
                    }
                    .disabled(controller.isBusy)
                    .confirmationDialog("Repair the local model?", isPresented: $confirmsRepair,
                                        titleVisibility: .visible, presenting: repairSelection) { selected in
                        Button("Download verified replacement") { controller.repair(selected) }
                    } message: { _ in
                        Text("Downloads a replacement and keeps the existing files.")
                    }
                } else {
                    Button("Download model") { controller.download() }
                        .disabled(controller.isBusy || !controller.descriptor.downloadApproved || !canDownload)
                }
                Button("Load model") { controller.load() }
                    .disabled(controller.isBusy || !canLoad)
                Button("Generate fixed test response") { controller.generate() }
                    .disabled(controller.isBusy || !isLoaded)
                Button("Cancel") { controller.cancel() }
                    .disabled(!controller.isBusy)
                Button("Unload model") {
                    localConversationEnabled = false
                    controller.unload()
                }
                    .disabled(!controller.canUnload)
                Button("Delete active download", role: .destructive) { confirmsDownloadDeletion = true }
                    .disabled(controller.isBusy || !canLoad)
            }

            Section("Fixed prompt") {
                Text("Reply with the single word ready.")
                    .foregroundStyle(.secondary)
            }

            if !controller.generatedResponse.isEmpty {
                Section("Response") {
                    Text(controller.generatedResponse)
                    if let metrics = controller.metrics {
                        Text(metricsDescription(metrics))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            #endif
        }
        .navigationTitle("Models")
        #if os(iOS)
        .task { controller.refresh() }
        .confirmationDialog("Delete the selected model download?", isPresented: $confirmsDownloadDeletion,
                            titleVisibility: .visible) {
            Button("Delete active download", role: .destructive) { controller.deleteDownload() }
        } message: {
            Text("Any retained installation or staged files stay on this device.")
        }
        #endif
    }

    #if os(iOS)
    @ViewBuilder
    private var stateRow: some View {
        switch controller.state {
        case .unchecked:
            if controller.isBusy {
                ProgressView("Checking local files")
            } else {
                Label("Local files have not been checked", systemImage: "questionmark.circle")
            }
        case .notDownloaded:
            Label("Not downloaded", systemImage: "arrow.down.circle")
        case let .downloading(completedBytes, totalBytes, completedFiles, totalFiles):
            VStack(alignment: .leading, spacing: 6) {
                Label("Downloading \(completedFiles) of \(totalFiles) files", systemImage: "arrow.down.circle")
                if totalBytes > 0 {
                    ProgressView(value: Double(completedBytes), total: Double(totalBytes))
                    Text("\(ByteCountFormatter.string(fromByteCount: completedBytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
        case let .ready(receipt):
            Label("Download verified (\(receipt.assets.count) files)", systemImage: "checkmark.circle")
        case .loading:
            HStack { ProgressView(); Text("Loading locally") }
        case .loaded:
            Label("Loaded locally", systemImage: "memorychip")
        case .generating:
            HStack { ProgressView(); Text("Generating locally") }
        case let .failed(message):
            VStack(alignment: .leading, spacing: 4) {
                Label("Failed", systemImage: "exclamationmark.triangle")
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var canCheckFiles: Bool {
        switch controller.state {
        case .unchecked, .failed: true
        default: false
        }
    }

    private var canDownload: Bool {
        if case .notDownloaded = controller.state { return true }
        if case .failed = controller.state { return true }
        return false
    }

    private var canLoad: Bool {
        if case .ready = controller.state { return true }
        return false
    }

    private var isLoaded: Bool {
        if case .loaded = controller.state { return true }
        return false
    }

    private func metricsDescription(_ metrics: LocalGenerationMetrics) -> String {
        if let rate = metrics.tokensPerSecond {
            return "\(metrics.generatedTokens) tokens at \(rate.formatted(.number.precision(.fractionLength(1)))) tokens/s"
        }
        return "\(metrics.generatedTokens) generated tokens"
    }
    #endif
}
