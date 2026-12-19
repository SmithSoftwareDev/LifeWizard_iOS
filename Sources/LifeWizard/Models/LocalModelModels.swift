import Foundation

/// Local download catalog. Model IDs are stable storage keys.
struct LocalModelDescriptor: Codable, Hashable, Sendable, Identifiable {
    let id: String
    let displayName: String
    let repository: String
    let license: String
    let attributionURL: URL
    let maximumSuggestedDownloadBytes: Int64

    static let qwen25HalfB = Self(
        id: "qwen25-0.5b-instruct-4bit",
        displayName: "Qwen2.5 0.5B Instruct (4-bit)",
        repository: "mlx-community/Qwen2.5-0.5B-Instruct-4bit",
        license: "Apache-2.0",
        attributionURL: URL(string: "https://huggingface.co/mlx-community/Qwen2.5-0.5B-Instruct-4bit")!,
        // A safety ceiling, not a claimed repository size. The resolved asset
        // manifest displays actual sizes before activation.
        maximumSuggestedDownloadBytes: 2_000_000_000
    )

    static let qwen25OneAndHalfB = Self(
        id: "qwen25-1.5b-instruct-4bit",
        displayName: "Qwen2.5 1.5B Instruct (4-bit)",
        repository: "mlx-community/Qwen2.5-1.5B-Instruct-4bit",
        license: "Apache-2.0",
        attributionURL: URL(string: "https://huggingface.co/mlx-community/Qwen2.5-1.5B-Instruct-4bit")!,
        maximumSuggestedDownloadBytes: 2_000_000_000
    )

    // The larger conversion is a candidate until its revision, license,
    // tokenizer template and weight manifest have been independently reviewed.
    var downloadApproved: Bool { self == .qwen25HalfB }

    static let available = [qwen25HalfB, qwen25OneAndHalfB]

    static func selected(id: String?) -> Self {
        available.first { $0.id == id } ?? qwen25HalfB
    }

}

struct LocalModelAsset: Codable, Equatable, Sendable, Identifiable {
    let relativePath: String
    let byteCount: Int64
    let sha256: String

    var id: String { relativePath }
}

/// Metadata used only while downloading. Small Git blobs may not have an LFS
/// SHA-256 in the source API; their local SHA-256 is calculated before a
/// receipt is created. LFS-backed assets must match their published digest.
struct LocalModelDownloadAsset: Equatable, Sendable, Identifiable {
    let relativePath: String
    let byteCount: Int64
    let expectedSHA256: String?
    var gitBlobOID: String? = nil

    var id: String { relativePath }
}

struct LocalModelDownloadPlan: Equatable, Sendable {
    let descriptor: LocalModelDescriptor
    let revision: String
    let assets: [LocalModelDownloadAsset]
}

/// Created only after an explicit download resolves an immutable repository
/// revision. The receipt is the activation boundary: files are not loadable
/// unless every listed byte count and digest has been verified.
struct LocalModelReceipt: Codable, Equatable, Sendable {
    let descriptorID: String
    let repository: String
    let revision: String
    let assets: [LocalModelAsset]
    let verifiedAt: Date
}

enum LocalModelState: Equatable, Sendable {
    case unchecked
    case notDownloaded
    case downloading(completedBytes: Int64, totalBytes: Int64, completedFiles: Int, totalFiles: Int)
    case ready(LocalModelReceipt)
    case loading(LocalModelReceipt)
    case loaded(LocalModelReceipt)
    case generating(LocalModelReceipt)
    case failed(String)

    var canPrepareLocalReply: Bool {
        switch self {
        case .unchecked, .ready, .loaded: true
        default: false
        }
    }

    /// Loading allocates a potentially large local runtime, so it is an
    /// exclusive operation just like downloading and generation.
    var isBusy: Bool {
        switch self {
        case .downloading, .loading, .generating: true
        case .unchecked, .notDownloaded, .ready, .loaded, .failed: false
        }
    }
}

/// Budget for a trial load, including room for tensor allocation and scratch
/// memory. Available memory can change after this check.
enum LocalModelLoadBudget {
    static func requiredBytes(for receipt: LocalModelReceipt) throws -> UInt64 {
        try LocalModelReceiptValidator.validate(receipt)
        let descriptor = LocalModelDescriptor.selected(id: receipt.descriptorID)
        var remaining = UInt64(descriptor.maximumSuggestedDownloadBytes)
        let ceiling = remaining
        for asset in receipt.assets {
            let size = UInt64(asset.byteCount)
            guard size <= remaining else { throw LocalModelValidationError.invalidByteCount }
            remaining -= size
        }
        return 2 * (ceiling - remaining) + 512 * 1024 * 1024
    }
}

enum LocalModelValidationError: LocalizedError, Equatable {
    case invalidRevision
    case unreviewedSource
    case invalidAssetPath
    case duplicateAssetPath
    case invalidDigest
    case invalidByteCount
    case missingConfiguration
    case missingTokenizer
    case missingWeights
    case tooManyAssets
    case unverifiedAssets
    case unexpectedAssetSet
    case assetDigestMismatch
    case invalidWeightIndex
    case promotionConflict

    var errorDescription: String? {
        switch self {
        case .unreviewedSource: "This conversion is awaiting revision, license and tokenizer verification. Download and loading are unavailable."
        case .invalidRevision: "The model source did not provide an immutable revision."
        case .invalidAssetPath: "The model manifest contains an unsafe file path."
        case .duplicateAssetPath: "The model manifest contains a duplicate file."
        case .invalidDigest: "The model manifest contains an invalid SHA-256 digest."
        case .invalidByteCount: "The model manifest contains an invalid file size."
        case .missingConfiguration: "The model is missing config.json."
        case .missingTokenizer: "The model is missing its tokenizer files."
        case .missingWeights: "The model is missing MLX weight files."
        case .tooManyAssets: "The model manifest contains too many files."
        case .unverifiedAssets: "The model files were not all verified before activation."
        case .unexpectedAssetSet: "The local files do not match the recorded model file list."
        case .assetDigestMismatch: "A local model file does not match its recorded SHA-256 digest."
        case .invalidWeightIndex: "The model weight index does not match the verified weight files."
        case .promotionConflict: "The installed model changed or a prior installation needs recovery. Existing files were kept."
        }
    }
}

enum LocalModelReceiptValidator {
    static let weightIndex = "model.safetensors.index.json"
    private static let unshardedWeights = "model.safetensors"
    private static let runtimeFiles: Set<String> = [
        "config.json", "generation_config.json", weightIndex, "tokenizer.json",
        "tokenizer_config.json", "special_tokens_map.json", "chat_template.jinja", "added_tokens.json"
    ]

    static func isRuntimeAssetName(_ name: String) -> Bool {
        runtimeFiles.contains(name) || isWeightFile(name)
    }

    static func isWeightFile(_ name: String) -> Bool {
        name == unshardedWeights ||
            name.range(of: #"^model-[0-9]{5}-of-[0-9]{5}\.safetensors\z"#, options: .regularExpression) != nil
    }

    static func validate(_ receipt: LocalModelReceipt) throws {
        guard receipt.revision.count >= 7,
              receipt.revision.allSatisfy({ $0.isASCII && ($0.isHexDigit) }) else {
            throw LocalModelValidationError.invalidRevision
        }
        guard !receipt.assets.isEmpty, receipt.assets.count <= 24 else {
            throw LocalModelValidationError.tooManyAssets
        }
        var seen = Set<String>()
        for asset in receipt.assets {
            guard isSafeRelativePath(asset.relativePath), isRuntimeAssetName(asset.relativePath) else { throw LocalModelValidationError.invalidAssetPath }
            guard seen.insert(asset.relativePath).inserted else { throw LocalModelValidationError.duplicateAssetPath }
            guard asset.byteCount > 0 else { throw LocalModelValidationError.invalidByteCount }
            guard asset.sha256.count == 64, asset.sha256.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw LocalModelValidationError.invalidDigest
            }
        }
        let paths = Set(receipt.assets.map(\.relativePath))
        guard paths.contains("config.json") else { throw LocalModelValidationError.missingConfiguration }
        guard paths.contains("tokenizer.json") && paths.contains("tokenizer_config.json") else {
            throw LocalModelValidationError.missingTokenizer
        }
        let weights = paths.filter(isWeightFile)
        guard !weights.isEmpty else { throw LocalModelValidationError.missingWeights }
        if weights.contains(unshardedWeights) {
            guard weights.count == 1 else { throw LocalModelValidationError.invalidWeightIndex }
        } else {
            // Require a full, consistently numbered shard set, including the
            // index. An index pointing to a subset is insufficient.
            let expected = Set((1...weights.count).map {
                String(format: "model-%05d-of-%05d.safetensors", $0, weights.count)
            })
            guard paths.contains(weightIndex), weights == expected else {
                throw LocalModelValidationError.invalidWeightIndex
            }
        }
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") &&
            !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
            path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

/// Narrow decoding model for the public repository metadata API. The returned
/// revision is stored before file URLs are constructed, so mutable `main`
/// references never become an active model directory.
struct HuggingFaceModelInfo: Decodable, Sendable {
    let sha: String
    let id: String
}

struct HuggingFaceTreeEntry: Decodable, Sendable {
    let path: String
    let type: String
    let size: Int64?
    let lfs: LFS?
    var oid: String? = nil

    struct LFS: Decodable, Sendable {
        let oid: String
        let size: Int64
    }
}

enum LocalModelManifestBuilder {
    static func isFullRevision(_ revision: String) -> Bool {
        revision.utf8.count == 40 && revision.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    static func plan(
        descriptor: LocalModelDescriptor,
        revision: String,
        entries: [HuggingFaceTreeEntry]
    ) throws -> LocalModelDownloadPlan {
        guard isFullRevision(revision) else { throw LocalModelValidationError.invalidRevision }
        let assets = try entries
            .filter { $0.type == "file" && isRuntimeAsset($0.path) }
            .map { entry -> LocalModelDownloadAsset in
                let byteCount = entry.lfs?.size ?? entry.size
                guard let byteCount, byteCount > 0 else { throw LocalModelValidationError.invalidByteCount }
                let expectedDigest = entry.lfs?.oid.lowercased()
                if let expectedDigest,
                   (expectedDigest.count != 64 || !expectedDigest.allSatisfy({ $0.isASCII && $0.isHexDigit })) {
                    throw LocalModelValidationError.invalidDigest
                }
                let blob = entry.oid?.lowercased()
                if expectedDigest == nil {
                    guard !LocalModelReceiptValidator.isWeightFile(entry.path),
                          byteCount <= 32 * 1_048_576, let blob, isFullRevision(blob) else {
                        throw LocalModelValidationError.invalidDigest
                    }
                }
                return LocalModelDownloadAsset(
                    relativePath: entry.path,
                    byteCount: byteCount,
                    expectedSHA256: expectedDigest, gitBlobOID: expectedDigest == nil ? blob : nil
                )
            }
            .sorted { $0.relativePath < $1.relativePath }
        let provisional = LocalModelReceipt(
            descriptorID: descriptor.id,
            repository: descriptor.repository,
            revision: revision.lowercased(),
            assets: assets.map { LocalModelAsset(relativePath: $0.relativePath, byteCount: $0.byteCount, sha256: String(repeating: "a", count: 64)) },
            verifiedAt: Date(timeIntervalSinceReferenceDate: 0)
        )
        try LocalModelReceiptValidator.validate(provisional)
        // Untrusted sizes must be bounded before the Apple downloader sums
        // them. Checked subtraction avoids overflow even for Int64.max input.
        var remaining = descriptor.maximumSuggestedDownloadBytes
        guard remaining > 0 else { throw LocalModelValidationError.invalidByteCount }
        for asset in assets {
            guard asset.byteCount <= remaining else { throw LocalModelValidationError.invalidByteCount }
            remaining -= asset.byteCount
        }
        return LocalModelDownloadPlan(descriptor: descriptor, revision: revision.lowercased(), assets: assets)
    }

    private static func isRuntimeAsset(_ path: String) -> Bool {
        guard LocalModelReceiptValidator.isSafeRelativePath(path) else { return false }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return LocalModelReceiptValidator.isRuntimeAssetName(name)
    }
}
