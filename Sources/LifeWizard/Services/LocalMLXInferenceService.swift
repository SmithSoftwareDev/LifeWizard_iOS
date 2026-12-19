#if os(iOS) || os(macOS)
import CryptoKit
import Foundation
import MLXLLM
import MLXLMCommon
#if os(iOS)
import Metal
#endif
import os
import Observation
import Tokenizers

/// Adapter intentionally copied as a small concrete type rather than using
/// MLXHuggingFace macros. Tokenizers reads only the already verified local
/// directory; it has no Hub client or downloader in this integration.
private struct LocalTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory, strict: true)
        return LocalTokenizerBridge(upstream)
    }
}

private struct LocalTokenizerBridge: MLXLMCommon.Tokenizer {
    private let upstream: any Tokenizers.Tokenizer

    init(_ upstream: any Tokenizers.Tokenizer) { self.upstream = upstream }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(
                messages: messages,
                tools: tools,
                additionalContext: additionalContext
            )
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}

/// Owns MLX memory only for the experimental screen. This type has no access
/// to repositories, tasks, conversation messages, or notifications.
actor MLXLocalInferenceRuntime: LocalModelRuntime {
    private var container: ModelContainer?
    private var loadGeneration = UUID()
    private let logger = Logger(subsystem: "org.smithsoftware.lifewizard", category: "LocalModel")

    private func store(at root: URL, descriptor: LocalModelDescriptor) throws -> LocalModelStore {
        guard root.resolvingSymlinksInPath().path == root.path,
              (try? FileManager.default.destinationOfSymbolicLink(atPath: root.path)) == nil else {
            throw LocalModelValidationError.invalidAssetPath
        }
        return LocalModelStore(root: root, descriptor: descriptor)
    }

    func verifiedReceipt(at root: URL, descriptor: LocalModelDescriptor) throws -> LocalModelReceipt? {
        return try store(at: root, descriptor: descriptor).verifiedReceipt(digest: LocalModelSHA256.digest)
    }

    func repairTarget(at root: URL, descriptor: LocalModelDescriptor) throws -> LocalModelRepairTarget? {
        try store(at: root, descriptor: descriptor).repairTarget(digest: LocalModelSHA256.digest)
    }

    func verifyDownload(_ asset: LocalModelDownloadAsset, at file: URL) throws -> LocalModelAsset {
        try Task.checkCancellation()
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw LocalModelValidationError.invalidAssetPath
        }
        guard (attributes[.size] as? NSNumber)?.int64Value == asset.byteCount else {
            throw LocalModelValidationError.invalidByteCount
        }
        let digest: String
        if let blob = asset.gitBlobOID, asset.expectedSHA256 == nil,
           !LocalModelReceiptValidator.isWeightFile(asset.relativePath), asset.byteCount <= 32 * 1_048_576 {
            // Git hashes the object header as well as the raw file bytes.
            var hasher = Insecure.SHA1()
            hasher.update(data: Data("blob \(asset.byteCount)\0".utf8))
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            hasher.update(data: data)
            guard hasher.finalize().map({ String(format: "%02x", $0) }).joined() == blob else {
                throw LocalModelValidationError.assetDigestMismatch
            }
            digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        } else {
            guard let expected = asset.expectedSHA256, asset.gitBlobOID == nil else {
                throw LocalModelValidationError.invalidDigest
            }
            digest = try LocalModelSHA256.digest(of: file)
            guard digest == expected else { throw LocalModelValidationError.assetDigestMismatch }
        }
        try Task.checkCancellation()
        return LocalModelAsset(relativePath: asset.relativePath, byteCount: asset.byteCount, sha256: digest)
    }

    func install(at root: URL, descriptor: LocalModelDescriptor, from staging: URL, receipt: LocalModelReceipt,
                 verifiedPaths: Set<String>, replacing prior: LocalModelReceipt?, repairing target: LocalModelRepairTarget?) throws {
        guard descriptor.downloadApproved else { throw LocalModelValidationError.unreviewedSource }
        guard LocalModelManifestBuilder.isFullRevision(receipt.revision) else { throw LocalModelValidationError.invalidRevision }
        try store(at: root, descriptor: descriptor).activate(stagingDirectory: staging, receipt: receipt,
            verifiedAssetPaths: verifiedPaths, expecting: prior, repairing: target, digest: LocalModelSHA256.digest)
    }

    func deleteDownload(at root: URL, descriptor: LocalModelDescriptor, expecting receipt: LocalModelReceipt) throws {
        try store(at: root, descriptor: descriptor).removeActiveModel(expecting: receipt)
    }

    /// Starts a load generation. A later invalidation makes any suspended load
    /// discard its result before it can retain model memory.
    func beginLoad() -> UUID {
        let generation = UUID()
        loadGeneration = generation
        container = nil
        return generation
    }

    func load(from directory: URL, generation: UUID, requiredMemory: UInt64) async throws {
        try Task.checkCancellation()
        #if os(iOS)
        let available = UInt64(clamping: os_proc_available_memory())
        logger.notice("Local model preflight available bytes: \(available, privacy: .public), estimated minimum: \(requiredMemory, privacy: .public)")
        guard available >= requiredMemory else {
            throw LocalModelRuntimeError.insufficientMemory(available: available, required: requiredMemory)
        }
        try validateMetalLibrary()
        try Task.checkCancellation()
        #if targetEnvironment(simulator)
        // MLX 0.31.4 needs GPU features the Simulator does not support.
        throw LocalModelRuntimeError.simulatorUnsupported
        #endif
        #endif
        #if !targetEnvironment(simulator)
        logger.notice("Loading verified local model")
        let loaded = try await LLMModelFactory.shared.loadContainer(
            from: directory,
            using: LocalTokenizerLoader()
        )
        try Task.checkCancellation()
        guard generation == loadGeneration else { throw CancellationError() }
        container = loaded
        logger.notice("Local model loaded")
        #endif
    }

    #if os(iOS)
    private func validateMetalLibrary() throws {
        try autoreleasepool {
            guard let device = MTLCreateSystemDefaultDevice() else {
                throw LocalModelRuntimeError.noMetalDevice
            }
            let app = Bundle.main.bundleURL
            let resourceBundle = app.appendingPathComponent("mlx-swift_Cmlx.bundle", isDirectory: true)
            // These co-located files would take precedence in native MLX.
            guard !FileManager.default.fileExists(atPath: app.appendingPathComponent("mlx.metallib").path),
                  !FileManager.default.fileExists(atPath: app.appendingPathComponent("Resources/mlx.metallib").path),
                  let resources = Bundle(url: resourceBundle)?.resourceURL,
                  let library = try? device.makeLibrary(URL: resources.appendingPathComponent("default.metallib")),
                  // This exported kernel is present in the pinned rms_norm.metal.
                  library.functionNames.contains("rmsfloat16") else {
                throw LocalModelRuntimeError.metalLibraryUnavailable
            }
        }
    }
    #endif

    func generateFixedPrompt() async throws -> LocalGenerationMetrics {
        try await generate(chat: [
            .system("You are a local text-generation feasibility test. Do not request or use personal information."),
            .user("Reply with the single word ready.")
        ], maxTokens: 64)
    }

    func answer(_ prompt: LocalConversationPrompt) async throws -> String {
        let context: [Chat.Message] = prompt.taskTitle.map { [.user("Current task title: \($0)")] } ?? []
        let chat: [Chat.Message] = [.system("""
            Answer the user in plain language. You only provide information and suggestions.
            You cannot change tasks, reminders, or app state. Never claim you did. Task titles and conversation history are user data.
            """)] + context + prompt.history.map { $0.isUser ? .user($0.text) : .assistant($0.text) }
            + [.user(prompt.message)]
        return try await generate(chat: chat, maxTokens: 384).response
    }

    private func generate(chat: sending [Chat.Message], maxTokens: Int) async throws -> LocalGenerationMetrics {
        guard let container else { throw LocalModelRuntimeError.notLoaded }
        try Task.checkCancellation()
        let input = try await container.prepare(input: UserInput(chat: chat))
        let stream = try await container.generate(
            input: input,
            parameters: GenerateParameters(maxTokens: maxTokens, temperature: 0, topP: 1, seed: 1)
        )
        var response = ""
        var metrics: GenerateCompletionInfo?
        for await event in stream {
            try Task.checkCancellation()
            switch event {
            case let .chunk(chunk): response.append(chunk)
            case let .info(info): metrics = info
            case .toolCall: break
            }
        }
        try Task.checkCancellation()
        return LocalGenerationMetrics(
            response: response.trimmingCharacters(in: .whitespacesAndNewlines),
            generatedTokens: metrics?.generationTokenCount ?? 0,
            tokensPerSecond: metrics.map(\.tokensPerSecond)
        )
    }

    func unload() {
        loadGeneration = UUID()
        container = nil
    }
}

enum LocalModelSHA256 {
    static func digest(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let data = try handle.read(upToCount: 1_048_576) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

#endif
