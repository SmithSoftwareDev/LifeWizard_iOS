import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum LocalModelRuntimeError: LocalizedError {
    case notLoaded
    case preloadFailed(String)
    case insufficientMemory(available: UInt64, required: UInt64)
    case noMetalDevice
    case metalLibraryUnavailable
    case simulatorUnsupported

    var errorDescription: String? {
        switch self {
        case let .preloadFailed(reason): reason
        case .notLoaded: "Load the verified local model before generating text."
        case let .insufficientMemory(available, required):
            "The local model load was stopped before allocating model weights. Available memory: \(available / 1_048_576) MiB. Minimum for this trial: \(required / 1_048_576) MiB."
        case .noMetalDevice: "Local inference needs a compatible Metal device."
        case .metalLibraryUnavailable:
            "This build has no compatible MLX Metal library. Verified model files are still on this device."
        case .simulatorUnsupported:
            "This MLX version requires a physical iPhone for inference. Verified model files have been kept."
        }
    }
}

struct LocalGenerationMetrics: Sendable, Equatable {
    let response: String
    let generatedTokens: Int
    let tokensPerSecond: Double?
}

protocol LocalModelRuntime: Actor {
    func verifiedReceipt(at root: URL, descriptor: LocalModelDescriptor) throws -> LocalModelReceipt?
    func repairTarget(at root: URL, descriptor: LocalModelDescriptor) throws -> LocalModelRepairTarget?
    func verifyDownload(_ asset: LocalModelDownloadAsset, at file: URL) throws -> LocalModelAsset
    func install(at root: URL, descriptor: LocalModelDescriptor, from staging: URL, receipt: LocalModelReceipt,
                 verifiedPaths: Set<String>, replacing prior: LocalModelReceipt?, repairing target: LocalModelRepairTarget?) throws
    func deleteDownload(at root: URL, descriptor: LocalModelDescriptor, expecting receipt: LocalModelReceipt) throws
    func beginLoad() -> UUID
    func load(from directory: URL, generation: UUID, requiredMemory: UInt64) async throws
    func generateFixedPrompt() async throws -> LocalGenerationMetrics
    func answer(_ prompt: LocalConversationPrompt) async throws -> String
    func unload()
}

@MainActor
@Observable
final class LocalModelTestController: LocalConversationResponding {
    // Keep one runtime across Models navigation so a cancelled native load
    // cannot overlap a fresh load from a newly presented screen.
    #if os(iOS) || os(macOS)
    static let shared = LocalModelTestController(runtime: MLXLocalInferenceRuntime())
    #endif

    private static let selectionKey = "LifeWizard.selectedLocalModel"
    private(set) var descriptor: LocalModelDescriptor
    private let applicationRoot: URL?
    private let fileManager: FileManager
    private let defaults: UserDefaults
    private var store: LocalModelStore? {
        applicationRoot.flatMap { try? LocalModelStore(applicationRoot: $0, descriptor: descriptor, fileManager: fileManager) }
    }
    private let runtime: any LocalModelRuntime
    private var operation: Task<Void, Never>?
    private var operationID: UUID?
    private var replyWork: Task<String, any Error>?
    private var releaseAfterReply = false
    private var isVerifyingInstallation = false
    private var isPreloading = false
    private var preloadAfterDrain = false
    private var pendingSelection: LocalModelDescriptor?

    var canSelect: Bool { !isBusy || isPreloading }

    var canUnload: Bool {
        if isPreloading || replyWork != nil { return true }
        if case .generating = state { return true }
        if case .loaded = state { return !isBusy }
        return false
    }

    private(set) var state: LocalModelState = .unchecked
    private(set) var repairTarget: LocalModelRepairTarget?
    private(set) var loadDiagnostic: String?
    private(set) var generatedResponse = ""
    private(set) var metrics: LocalGenerationMetrics?

    init(runtime: any LocalModelRuntime, applicationRoot: URL? = nil,
         fileManager: FileManager = .default, defaults: UserDefaults = .standard) {
        self.runtime = runtime
        self.fileManager = fileManager
        self.defaults = defaults
        descriptor = LocalModelDescriptor.selected(id: defaults.string(forKey: Self.selectionKey))
        self.applicationRoot = applicationRoot ?? (try? LocalModelStore.applicationSupportRoot(fileManager: fileManager))
        if self.applicationRoot == nil {
            state = .failed("Local model storage could not be prepared.")
        }
    }

    func select(_ selected: LocalModelDescriptor, preload: Bool) {
        guard LocalModelDescriptor.available.contains(selected), canSelect else { return }
        if isPreloading {
            cancel()
            pendingSelection = selected
            preloadAfterDrain = preload
            return
        }
        guard selected != descriptor else { return }
        descriptor = selected
        defaults.set(selected.id, forKey: Self.selectionKey)
        repairTarget = nil
        loadDiagnostic = nil
        generatedResponse = ""
        metrics = nil
        state = .unchecked
        begin { [weak self] id in
            guard let self else { return }
            await self.runtime.unload()
            self.finish(id: id, state: .unchecked)
            guard !Task.isCancelled else { return }
            if preload { self.load() } else { self.refresh() }
        }
    }

    var displayName: String { descriptor.displayName }
    var attributionURL: URL { descriptor.attributionURL }
    var isBusy: Bool { operation != nil || replyWork != nil || state.isBusy }

    func refresh() {
        guard !isBusy else { return }
        if case .loaded = state { return }
        guard let store else {
            state = .failed("Local model storage is unavailable.")
            return
        }
        isVerifyingInstallation = true
        state = .unchecked
        repairTarget = nil
        begin { [weak self] id in
            guard let self else { return }
            do {
                let receipt = try await self.runtime.verifiedReceipt(at: store.root, descriptor: store.descriptor)
                try Task.checkCancellation()
                if self.isPreloading, let receipt {
                    await self.finishPreload(id: id, receipt: receipt, store: store)
                    return
                }
                self.finish(id: id, state: receipt.map(LocalModelState.ready) ?? .notDownloaded)
            } catch is CancellationError {
                self.finish(id: id, state: .unchecked)
            } catch {
                await self.reportInvalidAssets(error, store: store, id: id)
            }
        }
    }

    func download() {
        startDownload(repairing: nil)
    }

    func repair(_ target: LocalModelRepairTarget) {
        guard repairTarget == target else { return }
        startDownload(repairing: target)
    }

    private func startDownload(repairing target: LocalModelRepairTarget?) {
        guard !isBusy, let store else { return }
        guard descriptor.downloadApproved else { state = .failed(LocalModelValidationError.unreviewedSource.localizedDescription); return }
        repairTarget = nil
        loadDiagnostic = nil
        state = .downloading(completedBytes: 0, totalBytes: 0, completedFiles: 0, totalFiles: 0)
        begin { [weak self] id in
            guard let self else { return }
            await self.download(descriptor: self.descriptor, store: store, id: id, repairing: target)
        }
    }

    /// Preload an installed, selected model through the same validation and
    /// exclusive operation boundary used by a conversation request.
    func load() {
        if isVerifyingInstallation, operation?.isCancelled == false {
            // Upgrade the existing verification in place. Waiters keep one
            // operation handle through both receipt verification and allocation.
            isPreloading = true
            return
        }
        if isBusy {
            // A later foreground event supersedes an earlier lifecycle cancel.
            // Repeated foreground events during a live preload simply join it.
            if !isPreloading || operation?.isCancelled == true { preloadAfterDrain = true }
            return
        }
        guard state.canPrepareLocalReply else { return }
        if case .loaded = state { return }
        isPreloading = true
        loadDiagnostic = nil
        begin { [weak self] id in
            guard let self else { return }
            do {
                let receipt = try await self.receiptForReply()
                if Task.isCancelled {
                    await self.runtime.unload()
                    self.finish(id: id, state: .ready(receipt))
                } else {
                    self.finish(id: id, state: .loaded(receipt))
                }
            } catch {
                self.finish(id: id, state: self.state)
            }
        }
    }

    private func reportInvalidAssets(_ error: any Error, store: LocalModelStore, id: UUID) async {
        let target = try? await runtime.repairTarget(at: store.root, descriptor: store.descriptor)
        guard operationID == id else { return }
        guard !Task.isCancelled else { finish(id: id, state: .unchecked); return }
        repairTarget = target
        finish(id: id, state: invalidAssetsState(for: error))
    }

    private func invalidAssetsState(for error: any Error) -> LocalModelState {
        let reason = (error as? LocalModelValidationError)?.localizedDescription
            ?? "The local model could not read or load the local model files. Check the device logs."
        return .failed("\(reason) No model files were removed.")
    }

    private func allocateVerifiedModel(_ receipt: LocalModelReceipt, directory: URL) async throws {
        guard descriptor.downloadApproved else { throw LocalModelValidationError.unreviewedSource }
        let required = try LocalModelLoadBudget.requiredBytes(for: receipt)
        let generation = await runtime.beginLoad()
        try Task.checkCancellation()
        try await runtime.load(from: directory, generation: generation, requiredMemory: required)
        try Task.checkCancellation()
    }

    var preparingConversation: Bool {
        guard replyWork != nil else { return false }
        switch state {
        case .unchecked, .ready, .loading: return true
        default: return false
        }
    }

    func checkAvailability() throws {
        if isPreloading, operation?.isCancelled == false, replyWork == nil { return }
        guard !isBusy else { throw IntentSubmissionError.busy }
        guard store != nil, state.canPrepareLocalReply else { throw LocalConversationError.notLoaded }
    }

    private func receiptForReply() async throws -> LocalModelReceipt {
        if case let .loaded(receipt) = state { return receipt }
        guard let store else {
            state = .failed("Local model storage is unavailable.")
            throw LocalConversationError.notLoaded
        }
        let receipt: LocalModelReceipt
        do {
            guard let verified = try await runtime.verifiedReceipt(at: store.root, descriptor: store.descriptor) else {
                state = .notDownloaded
                throw LocalConversationError.notLoaded
            }
            receipt = verified
        } catch is CancellationError {
            throw CancellationError()
        } catch LocalConversationError.notLoaded {
            throw LocalConversationError.notLoaded
        } catch {
            state = invalidAssetsState(for: error)
            repairTarget = try? await runtime.repairTarget(at: store.root, descriptor: store.descriptor)
            throw error
        }
        return try await loadVerified(receipt, store: store)
    }

    private func finishPreload(id: UUID, receipt: LocalModelReceipt, store: LocalModelStore) async {
        do {
            _ = try await loadVerified(receipt, store: store)
            if Task.isCancelled {
                await runtime.unload()
                finish(id: id, state: .ready(receipt))
                return
            }
            finish(id: id, state: .loaded(receipt))
        } catch {
            finish(id: id, state: state)
        }
    }

    private func loadVerified(_ receipt: LocalModelReceipt, store: LocalModelStore) async throws -> LocalModelReceipt {
        try Task.checkCancellation()
        state = .loading(receipt)
        do {
            try await allocateVerifiedModel(receipt, directory: store.activeDirectory)
            return receipt
        } catch {
            await runtime.unload()
            if error is CancellationError || error is LocalModelRuntimeError {
                state = .ready(receipt)
                if !(error is CancellationError) { loadDiagnostic = error.localizedDescription }
            } else {
                state = invalidAssetsState(for: error)
                repairTarget = try? await runtime.repairTarget(at: store.root, descriptor: store.descriptor)
            }
            throw error
        }
    }

    func reply(to prompt: LocalConversationPrompt) async throws -> String {
        try checkAvailability()
        try Task.checkCancellation()
        loadDiagnostic = nil
        let preload = isPreloading ? operation : nil
        let selectedID = descriptor.id
        let work = Task {
            let receipt: LocalModelReceipt
            if let preload {
                // Cancelling this waiter releases only its generation reservation.
                // A shared startup load remains owned by the lifecycle controller.
                try await PendingIntentInference<Void>().value { await preload.value }
                try Task.checkCancellation()
                guard self.descriptor.id == selectedID else { throw CancellationError() }
                guard case let .loaded(loaded) = self.state else {
                    if let diagnostic = self.loadDiagnostic { throw LocalModelRuntimeError.preloadFailed(diagnostic) }
                    if case let .failed(reason) = self.state { throw LocalModelRuntimeError.preloadFailed(reason) }
                    throw LocalConversationError.notLoaded
                }
                receipt = loaded
            } else {
                receipt = try await self.receiptForReply()
            }
            self.state = .generating(receipt)
            do {
                try Task.checkCancellation()
                let answer = try LocalConversationError.checkedReply(await self.runtime.answer(prompt))
                try Task.checkCancellation()
                self.state = .loaded(receipt)
                return "\(self.displayName) · Read-only reply\n" + answer
            } catch {
                if error is CancellationError {
                    self.state = .loaded(receipt)
                } else {
                    await self.runtime.unload()
                    self.state = .ready(receipt)
                    self.loadDiagnostic = error.localizedDescription
                }
                throw error
            }
        }
        replyWork = work
        defer {
            replyWork = nil
            releaseAfterReply = false
            resumeDeferredPreload()
        }
        let result = await withTaskCancellationHandler {
            await work.result
        } onCancel: {
            work.cancel()
        }
        if releaseAfterReply {
            if case let .loaded(receipt) = state {
                await runtime.unload()
                state = .ready(receipt)
            }
            throw CancellationError()
        }
        try Task.checkCancellation()
        return try result.get()
    }

    func generate() {
        guard !isBusy, case let .loaded(receipt) = state else { return }
        generatedResponse = ""
        metrics = nil
        state = .generating(receipt)
        begin { [weak self] id in
            guard let self else { return }
            do {
                let result = try await self.runtime.generateFixedPrompt()
                try Task.checkCancellation()
                guard self.operationID == id else { return }
                self.generatedResponse = result.response
                self.metrics = result
                self.finish(id: id, state: .loaded(receipt))
            } catch is CancellationError {
                await self.runtime.unload()
                self.finishCancellation(id: id, receipt: receipt)
            } catch {
                await self.runtime.unload()
                self.loadDiagnostic = "The local model could not generate a response. Check the device logs."
                self.finish(id: id, state: .ready(receipt))
            }
        }
    }

    /// Cancelling a Swift task invalidates the result promptly. MLX may finish
    /// an in-flight GPU operation before its memory can be released, so this
    /// does not claim to abort hardware work synchronously.
    func cancel() {
        preloadAfterDrain = false
        if let replyWork {
            if isPreloading { operation?.cancel() }
            releaseAfterReply = true
            replyWork.cancel()
        } else if let operation {
            operation.cancel()
        } else {
            unload()
        }
    }

    func unload() {
        preloadAfterDrain = false
        if isPreloading || replyWork != nil { cancel(); return }
        if case .generating = state { operation?.cancel(); return }
        guard !isBusy, case let .loaded(receipt) = state else { return }
        begin { [weak self] id in
            guard let self else { return }
            await self.runtime.unload()
            self.finish(id: id, state: .ready(receipt))
        }
    }

    func deleteDownload() {
        guard !isBusy, let store, case let .ready(receipt) = state else { return }
        begin { [weak self] id in
            guard let self else { return }
            do {
                try await self.runtime.deleteDownload(at: store.root, descriptor: store.descriptor, expecting: receipt)
                self.loadDiagnostic = nil
                self.generatedResponse = ""
                self.metrics = nil
                self.finish(id: id, state: .notDownloaded)
            } catch is CancellationError {
                self.finish(id: id, state: .unchecked)
            } catch {
                self.finish(id: id, state: .failed("Could not delete the local model: \(error.localizedDescription)"))
            }
        }
    }

    private func begin(_ work: @escaping @MainActor (UUID) async -> Void) {
        let id = UUID()
        operationID = id
        operation = Task { await work(id) }
    }

    private func finish(id: UUID, state: LocalModelState) {
        guard operationID == id else { return }
        operation = nil
        operationID = nil
        self.state = state
        isPreloading = false
        isVerifyingInstallation = false
        resumeDeferredPreload()
    }

    private func resumeDeferredPreload() {
        guard !isBusy else { return }
        if let selected = pendingSelection {
            pendingSelection = nil
            if selected != descriptor {
                let preload = preloadAfterDrain
                preloadAfterDrain = false
                select(selected, preload: preload)
                return
            }
        }
        guard preloadAfterDrain else { return }
        preloadAfterDrain = false
        load()
    }

    private func finishCancellation(id: UUID, receipt: LocalModelReceipt?) {
        guard operationID == id else { return }
        finish(id: id, state: receipt.map(LocalModelState.ready) ?? .notDownloaded)
    }

    private func download(descriptor: LocalModelDescriptor, store: LocalModelStore, id: UUID,
                          repairing target: LocalModelRepairTarget?) async {
        do {
            let prior: LocalModelReceipt?
            if let target {
                guard try await runtime.repairTarget(at: store.root, descriptor: store.descriptor) == target else {
                    throw LocalModelValidationError.promotionConflict
                }
                prior = nil
            } else {
                prior = try await runtime.verifiedReceipt(at: store.root, descriptor: store.descriptor)
            }
            try Task.checkCancellation()
            let plan = try await resolvePlan(for: descriptor)
            let totalBytes = plan.assets.reduce(Int64.zero) { $0 + $1.byteCount }
            guard totalBytes <= descriptor.maximumSuggestedDownloadBytes else {
                throw LocalModelValidationError.invalidByteCount
            }
            try Task.checkCancellation()
            let staging = try store.prepareStagingDirectory()
            var verifiedAssets = [LocalModelAsset]()
            var completedBytes: Int64 = 0
            for asset in plan.assets {
                try Task.checkCancellation()
                let temporary = try await downloadAsset(asset, repository: descriptor.repository, revision: plan.revision)
                try Task.checkCancellation()
                let destination = try store.fileURL(for: asset, in: staging)
                try FileManager.default.moveItem(at: temporary, to: destination)
                let verified = try await runtime.verifyDownload(asset, at: destination)
                try Task.checkCancellation()
                guard operationID == id else { throw CancellationError() }
                verifiedAssets.append(verified)
                completedBytes += asset.byteCount
                state = .downloading(completedBytes: completedBytes, totalBytes: totalBytes,
                    completedFiles: verifiedAssets.count, totalFiles: plan.assets.count)
            }
            try Task.checkCancellation()
            guard operationID == id else { throw CancellationError() }
            let receipt = LocalModelReceipt(
                descriptorID: descriptor.id,
                repository: descriptor.repository,
                revision: plan.revision,
                assets: verifiedAssets,
                verifiedAt: Date()
            )
            try await runtime.install(at: store.root, descriptor: store.descriptor, from: staging, receipt: receipt,
                verifiedPaths: Set(verifiedAssets.map(\.relativePath)), replacing: prior, repairing: target)
            finish(id: id, state: .ready(receipt))
        } catch is CancellationError {
            // Keep staged bytes available for review, along with the active
            // model or the backup if a promotion was interrupted.
            finish(id: id, state: .unchecked)
        } catch {
            let offer = try? await runtime.repairTarget(at: store.root, descriptor: store.descriptor)
            guard operationID == id else { return }
            guard !Task.isCancelled else { finish(id: id, state: .unchecked); return }
            repairTarget = offer
            finish(id: id, state: .failed("Download was not activated: \(error.localizedDescription) Files were kept."))
        }
    }

    private func resolvePlan(for descriptor: LocalModelDescriptor) async throws -> LocalModelDownloadPlan {
        let encodedRepository = descriptor.repository.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
        let infoURL = URL(string: "https://huggingface.co/api/models/\(encodedRepository)")!
        let (infoData, infoResponse) = try await URLSession.shared.data(from: infoURL)
        guard infoResponse.url == infoURL, (infoResponse as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let info = try JSONDecoder().decode(HuggingFaceModelInfo.self, from: infoData)
        guard info.id == descriptor.repository, LocalModelManifestBuilder.isFullRevision(info.sha) else { throw LocalModelValidationError.invalidRevision }
        let revision = info.sha.lowercased()
        let treeURL = URL(string: "https://huggingface.co/api/models/\(encodedRepository)/tree/\(revision)?recursive=true&expand=true")!
        let (treeData, treeResponse) = try await URLSession.shared.data(from: treeURL)
        guard treeResponse.url == treeURL, let response = treeResponse as? HTTPURLResponse,
              response.statusCode == 200, response.value(forHTTPHeaderField: "Link")?.contains("rel=\"next\"") != true else {
            throw URLError(.badServerResponse)
        }
        let entries = try JSONDecoder().decode([HuggingFaceTreeEntry].self, from: treeData)
        return try LocalModelManifestBuilder.plan(descriptor: descriptor, revision: revision, entries: entries)
    }

    private func downloadAsset(_ asset: LocalModelDownloadAsset, repository: String, revision: String) async throws -> URL {
        let encodedRepository = repository.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
        let encodedPath = asset.relativePath.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
        }.joined(separator: "/")
        let url = URL(string: "https://huggingface.co/\(encodedRepository)/resolve/\(revision)/\(encodedPath)?download=true")!
        let (temporary, response) = try await URLSession.shared.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return temporary
    }
}
