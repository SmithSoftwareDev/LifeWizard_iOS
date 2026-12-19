import Foundation
import XCTest
@testable import LifeWizard

final class LocalModelStorageTests: XCTestCase {
    func testConversationCanColdStartOnlyFromLocalLoadableStates() {
        let receipt = LocalModelReceipt(descriptorID: "fixture", repository: "fixture",
            revision: "fixture", assets: [], verifiedAt: Date())
        for state in [LocalModelState.unchecked, .ready(receipt), .loaded(receipt)] {
            XCTAssertTrue(state.canPrepareLocalReply)
        }
        for state in [LocalModelState.notDownloaded, .failed("Invalid assets"), .loading(receipt),
                      .generating(receipt), .downloading(completedBytes: 0, totalBytes: 1, completedFiles: 0, totalFiles: 1)] {
            XCTAssertFalse(state.canPrepareLocalReply)
        }
    }

    func testCleanupRejectsSymlinkFollowedByParentComponent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalModelStore(root: root.appendingPathComponent("models"))
        let stage = try store.prepareStagingDirectory()
        let outside = root.appendingPathComponent("outside")
        let child = outside.appendingPathComponent("child")
        let unrelated = outside.appendingPathComponent(stage.lastPathComponent)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        let sentinel = unrelated.appendingPathComponent("keep")
        try Data("Synthetic unrelated file".utf8).write(to: sentinel)
        let link = store.stagingRoot.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: child)
        let alias = URL(fileURLWithPath: link.path + "/../" + stage.lastPathComponent, isDirectory: true)
        XCTAssertThrowsError(try store.fileURL(relativePath: "config.json", in: alias))
        store.discardStagingDirectory(alias)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
    }

    func testCleanupRejectsPrefixSiblingAndStagingRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalModelStore(root: root)
        let stage = try store.prepareStagingDirectory()
        let sibling = root.appendingPathComponent("staging-other")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let sentinel = sibling.appendingPathComponent("keep")
        try Data("private synthetic data".utf8).write(to: sentinel)
        store.discardStagingDirectory(sibling)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))
        store.discardStagingDirectory(store.stagingRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
        store.discardStagingDirectory(stage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }

    func testAssetResolverRejectsSymlinkEscapesAndMalformedComponents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalModelStore(root: root.appendingPathComponent("models"))
        let stage = try store.prepareStagingDirectory()
        let outside = root.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: stage.appendingPathComponent("escape"), withDestinationURL: outside)
        XCTAssertThrowsError(try store.fileURL(relativePath: "escape/config.json", in: stage))
        XCTAssertThrowsError(try store.fileURL(relativePath: "config.json", in: outside))
        for path in ["a//config.json", "config.json/", "config\u{0000}.json", "config\n.json", "./config.json", "../config.json"] {
            XCTAssertFalse(LocalModelReceiptValidator.isSafeRelativePath(path), path)
        }
        XCTAssertEqual(try store.fileURL(relativePath: "nested/config.json", in: stage), stage.appendingPathComponent("nested/config.json"))
    }

    func testActivationRejectsDirectoryOutsideOwnedStaging() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalModelStore(root: root.appendingPathComponent("models"))
        let outside = root.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let receipt = validReceipt()
        for asset in receipt.assets { try Data(repeating: 1, count: Int(asset.byteCount)).write(to: outside.appendingPathComponent(asset.relativePath)) }
        XCTAssertThrowsError(try store.activate(stagingDirectory: outside, receipt: receipt, verifiedAssetPaths: Set(receipt.assets.map(\.relativePath)), digest: syntheticDigest))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.activeDirectory.path))
    }

    func testManifestRejectsOverflowAndExcessBudgetWithoutTrapping() throws {
        var entries = requiredEntries()
        entries[0] = .init(path: "config.json", type: "file", size: Int64.max, lfs: .init(oid: String(repeating: "a", count: 64), size: Int64.max))
        XCTAssertThrowsError(try LocalModelManifestBuilder.plan(descriptor: .qwen25HalfB, revision: String(repeating: "a", count: 40), entries: entries))
        entries[0] = .init(path: "config.json", type: "file", size: 2_000_000_000, lfs: .init(oid: String(repeating: "a", count: 64), size: 2_000_000_000))
        XCTAssertThrowsError(try LocalModelManifestBuilder.plan(descriptor: .qwen25HalfB, revision: String(repeating: "a", count: 40), entries: entries))
    }

    func testModelLoadBudgetIncludesHeadroomAndRejectsOutOfBoundsReceipts() throws {
        let receipt = validReceipt()
        let bytes = receipt.assets.reduce(UInt64(0)) { $0 + UInt64($1.byteCount) }
        XCTAssertEqual(try LocalModelLoadBudget.requiredBytes(for: receipt), bytes * 2 + 512 * 1024 * 1024)

        let oversizedAssets = receipt.assets.map { asset in
            LocalModelAsset(relativePath: asset.relativePath, byteCount: Int64.max, sha256: asset.sha256)
        }
        let oversized = LocalModelReceipt(descriptorID: receipt.descriptorID, repository: receipt.repository,
                                         revision: receipt.revision, assets: oversizedAssets, verifiedAt: receipt.verifiedAt)
        XCTAssertThrowsError(try LocalModelLoadBudget.requiredBytes(for: oversized)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .invalidByteCount)
        }
    }

    func testCatalogUsesExplicitDisposableLocalModelOnly() {
        let descriptor = LocalModelDescriptor.qwen25HalfB
        XCTAssertEqual(descriptor.repository, "mlx-community/Qwen2.5-0.5B-Instruct-4bit")
        XCTAssertEqual(descriptor.license, "Apache-2.0")
        XCTAssertLessThanOrEqual(descriptor.maximumSuggestedDownloadBytes, 2_000_000_000)
        XCTAssertTrue(descriptor.attributionURL.absoluteString.hasPrefix("https://huggingface.co/"))
    }

    func testLoadingStateIsExclusiveLikeDownloadAndGeneration() {
        let receipt = validReceipt()
        XCTAssertTrue(LocalModelState.downloading(completedBytes: 0, totalBytes: 1, completedFiles: 0, totalFiles: 1).isBusy)
        XCTAssertTrue(LocalModelState.loading(receipt).isBusy)
        XCTAssertTrue(LocalModelState.generating(receipt).isBusy)
        XCTAssertFalse(LocalModelState.ready(receipt).isBusy)
        XCTAssertFalse(LocalModelState.loaded(receipt).isBusy)
    }

    func testDownloadAssetUsesTheValidatedPathResolver() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LifeWizardLocalModelPaths-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalModelStore(root: root)
        let staging = try store.prepareStagingDirectory()
        let asset = LocalModelDownloadAsset(
            relativePath: "tokenizer.json",
            byteCount: 7,
            expectedSHA256: nil
        )

        XCTAssertEqual(try store.fileURL(for: asset, in: staging), staging.appendingPathComponent("tokenizer.json"))
        XCTAssertThrowsError(try store.fileURL(
            for: LocalModelDownloadAsset(relativePath: "../task-store", byteCount: 1, expectedSHA256: nil),
            in: staging
        )) { error in
            XCTAssertEqual(error as? LocalModelValidationError, .invalidAssetPath)
        }
        XCTAssertThrowsError(try store.fileURL(
            for: LocalModelDownloadAsset(relativePath: "/absolute-model", byteCount: 1, expectedSHA256: nil),
            in: staging
        )) { error in
            XCTAssertEqual(error as? LocalModelValidationError, .invalidAssetPath)
        }
    }

    func testReceiptRequiresImmutableRevisionAndRequiredLocalAssets() throws {
        var receipt = validReceipt()
        XCTAssertNoThrow(try LocalModelReceiptValidator.validate(receipt))

        receipt = LocalModelReceipt(
            descriptorID: receipt.descriptorID,
            repository: receipt.repository,
            revision: "main",
            assets: receipt.assets,
            verifiedAt: receipt.verifiedAt
        )
        XCTAssertThrowsError(try LocalModelReceiptValidator.validate(receipt)) { error in
            XCTAssertEqual(error as? LocalModelValidationError, .invalidRevision)
        }

        XCTAssertFalse(LocalModelReceiptValidator.isSafeRelativePath("../config.json"))
        XCTAssertFalse(LocalModelReceiptValidator.isSafeRelativePath("/config.json"))
        XCTAssertFalse(LocalModelReceiptValidator.isSafeRelativePath("folder\\config.json"))
    }

    #if canImport(CryptoKit) && (os(iOS) || os(macOS))
    func testDownloadedGitBlobMatchesTrustedTreeObjectIncludingHeader() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("abc".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let runtime = MLXLocalInferenceRuntime()
        let asset = LocalModelDownloadAsset(relativePath: "config.json", byteCount: 3, expectedSHA256: nil,
            gitBlobOID: "f2ba8f84ab5c1bce84a7b441cb1959cfc7093b7f")
        let verified = try await runtime.verifyDownload(asset, at: file)
        XCTAssertEqual(verified.sha256, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        try Data("abd".utf8).write(to: file)
        do { _ = try await runtime.verifyDownload(asset, at: file); XCTFail("Wrong Git object accepted") }
        catch LocalModelValidationError.assetDigestMismatch {}
    }
    #endif

    func testDownloadRequiresFullRevisionAndIndependentDigests() throws {
        let revision = String(repeating: "a", count: 40)
        let entries = requiredEntries()
        for bad in ["abc1234", revision + "0", String(repeating: "g", count: 40)] {
            XCTAssertThrowsError(try LocalModelManifestBuilder.plan(descriptor: .qwen25HalfB, revision: bad, entries: entries)) {
                XCTAssertEqual($0 as? LocalModelValidationError, .invalidRevision)
            }
        }
        for index in [0, 1] {
            var corrupt = entries
            corrupt[index] = .init(path: entries[index].path, type: "file", size: 3, lfs: nil,
                                   oid: index == 1 ? revision : nil)
            XCTAssertThrowsError(try LocalModelManifestBuilder.plan(descriptor: .qwen25HalfB, revision: revision, entries: corrupt)) {
                XCTAssertEqual($0 as? LocalModelValidationError, .invalidDigest)
            }
        }
        XCTAssertFalse(LocalModelDescriptor.qwen25OneAndHalfB.downloadApproved)
        XCTAssertTrue(LocalModelDescriptor.qwen25HalfB.downloadApproved)
        XCTAssertNoThrow(try LocalModelReceiptValidator.validate(validReceipt()))
    }

    func testManifestBuilderRecordsLFSHashesAndAllowsSmallGitBlobs() throws {
        let descriptor = LocalModelDescriptor.qwen25HalfB
        let entries = requiredEntries()
        let plan = try LocalModelManifestBuilder.plan(
            descriptor: descriptor,
            revision: String(repeating: "a", count: 40),
            entries: entries
        )
        XCTAssertEqual(plan.assets.map(\.relativePath), ["config.json", "model.safetensors", "tokenizer.json", "tokenizer_config.json"])
        XCTAssertEqual(plan.assets.first?.expectedSHA256, String(repeating: "a", count: 64))

        var gitBlob = entries
        gitBlob[0] = HuggingFaceTreeEntry(path: "config.json", type: "file", size: 3, lfs: nil, oid: String(repeating: "c", count: 40))
        let blobPlan = try LocalModelManifestBuilder.plan(
            descriptor: descriptor,
            revision: String(repeating: "a", count: 40),
            entries: gitBlob
        )
        XCTAssertEqual(blobPlan.assets.first?.gitBlobOID, String(repeating: "c", count: 40))
        XCTAssertNil(blobPlan.assets.first?.expectedSHA256)

        let withReadme = entries + [HuggingFaceTreeEntry(path: "README.md", type: "file", size: 8, lfs: lfs("b"))]
        let unchanged = try LocalModelManifestBuilder.plan(
            descriptor: descriptor,
            revision: String(repeating: "a", count: 40),
            entries: withReadme
        )
        XCTAssertEqual(unchanged.assets, plan.assets)
    }

    func testStoreRejectsIncompleteOrUnverifiedStagingBeforeActivation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LifeWizardLocalModelTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalModelStore(root: directory)
        let receipt = validReceipt()
        let stage = try store.prepareStagingDirectory()
        for asset in receipt.assets.dropLast() {
            let file = try store.fileURL(for: asset, in: stage)
            try Data(repeating: 0, count: Int(asset.byteCount)).write(to: file)
        }
        XCTAssertThrowsError(try store.activate(
            stagingDirectory: stage,
            receipt: receipt,
            verifiedAssetPaths: Set(receipt.assets.map(\.relativePath)), digest: syntheticDigest
        )) { error in
            XCTAssertEqual(error as? LocalModelValidationError, .invalidByteCount)
        }

        let completeStage = try store.prepareStagingDirectory()
        for asset in receipt.assets {
            let file = try store.fileURL(for: asset, in: completeStage)
            try Data(repeating: 0, count: Int(asset.byteCount)).write(to: file)
        }
        XCTAssertThrowsError(try store.activate(
            stagingDirectory: completeStage,
            receipt: receipt,
            verifiedAssetPaths: [], digest: syntheticDigest
        )) { error in
            XCTAssertEqual(error as? LocalModelValidationError, .unverifiedAssets)
        }
        XCTAssertNil(try store.receipt())
    }

    func testVerifiedActivationAndDeletionNeverTouchAnyOtherStore() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LifeWizardLocalModelTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalModelStore(root: directory)
        let receipt = validReceipt()
        let stage = try store.prepareStagingDirectory()
        for asset in receipt.assets {
            let file = try store.fileURL(for: asset, in: stage)
            try Data(repeating: 1, count: Int(asset.byteCount)).write(to: file)
        }
        try store.activate(
            stagingDirectory: stage,
            receipt: receipt,
            verifiedAssetPaths: Set(receipt.assets.map(\.relativePath)), digest: syntheticDigest
        )
        XCTAssertEqual(try store.receipt(), receipt)
        try store.removeActiveModel(expecting: receipt)
        XCTAssertNil(try store.receipt())
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
    }

    func testActiveModelRequiresExactFileSetAndDigestsWithoutRemovingFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LifeWizardLocalModelTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalModelStore(root: directory)
        let files = [
            ("config.json", "abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            ("model.safetensors", "defgh", "383395a769131d15c1c6fc57c6abdb759ace9809c1ad20d1f491d90f7f02650e"),
            ("tokenizer.json", "ijklmno", "ff9768f7d088b78454ada5efb009e5ff87a6ca44249eb3443a77ffb60733d47a"),
            ("tokenizer_config.json", "pqrstuvwx", "f81beb4b4a398f61ae1c48367d51b39ddc7964abab5d0a837e19bb226f365101"),
        ]
        let descriptor = LocalModelDescriptor.qwen25HalfB
        let receipt = LocalModelReceipt(descriptorID: descriptor.id, repository: descriptor.repository,
            revision: "abcdef0123456789", assets: files.map { path, text, hash in
                LocalModelAsset(relativePath: path, byteCount: Int64(text.utf8.count), sha256: hash)
            }, verifiedAt: Date(timeIntervalSinceReferenceDate: 1))
        func digest(_ url: URL) throws -> String {
            #if os(iOS) || os(macOS)
            return try LocalModelSHA256.digest(of: url)
            #else
            // The Linux target verifies the storage gate with tiny known-value files.
            let text = try String(contentsOf: url, encoding: .utf8)
            return files.first { $0.1 == text }?.2 ?? String(repeating: "0", count: 64)
            #endif
        }

        XCTAssertNil(try store.verifiedReceipt(digest: digest))
        let stage = try store.prepareStagingDirectory()
        for (path, text, _) in files {
            let url = try store.fileURL(relativePath: path, in: stage)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try store.activate(stagingDirectory: stage, receipt: receipt, verifiedAssetPaths: Set(receipt.assets.map(\.relativePath)), digest: syntheticDigest)
        #if os(macOS) || os(iOS)
        // Observe the previous validator's inputs without logging any absolute paths.
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let expected = Set((files.map { $0.0 } + [LocalModelStore.receiptFileName]).map {
            store.activeDirectory.appendingPathComponent($0).path
        })
        if let enumerator = FileManager.default.enumerator(at: store.activeDirectory, includingPropertiesForKeys: Array(keys)) {
            for case let entry as URL in enumerator.prefix(8) {
                let properties = try entry.resourceValues(forKeys: keys)
                let sameRoot = entry.path.hasPrefix(store.activeDirectory.path + "/")
                let resolvedMatch = expected.contains(entry.resolvingSymlinksInPath().path)
                print("LW_MODEL_FIXTURE name=\(entry.lastPathComponent) sameRoot=\(sameRoot) rawMatch=\(expected.contains(entry.path)) resolvedMatch=\(resolvedMatch) dir=\(String(describing: properties.isDirectory)) regular=\(String(describing: properties.isRegularFile)) symlink=\(String(describing: properties.isSymbolicLink))")
            }
        }
        #endif
        XCTAssertEqual(try store.verifiedReceipt(digest: digest), receipt)
        let receiptURL = store.activeDirectory.appendingPathComponent(LocalModelStore.receiptFileName)
        let originalReceiptBytes = try Data(contentsOf: receiptURL)
        let weights = store.activeDirectory.appendingPathComponent(files[1].0)
        let extra = weights.deletingLastPathComponent().appendingPathComponent("unrecorded.safetensors")
        try Data("extra".utf8).write(to: extra)
        XCTAssertThrowsError(try store.verifiedReceipt(digest: digest)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .unexpectedAssetSet)
        }
        XCTAssertEqual(try Data(contentsOf: extra), Data("extra".utf8))
        try FileManager.default.removeItem(at: extra)

        let hidden = store.activeDirectory.appendingPathComponent(".unrecorded")
        try Data("hidden".utf8).write(to: hidden)
        XCTAssertThrowsError(try store.verifiedReceipt(digest: digest)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .unexpectedAssetSet)
        }
        try FileManager.default.removeItem(at: hidden)
        try FileManager.default.createSymbolicLink(at: extra, withDestinationURL: weights)
        XCTAssertThrowsError(try store.verifiedReceipt(digest: digest)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .invalidAssetPath)
        }
        try FileManager.default.removeItem(at: extra)

        let corrupt = Data("DEFGH".utf8)
        try corrupt.write(to: weights)
        XCTAssertThrowsError(try store.verifiedReceipt(digest: digest)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .assetDigestMismatch)
        }
        XCTAssertEqual(try Data(contentsOf: weights), corrupt)
        try FileManager.default.moveItem(at: weights, to: directory.appendingPathComponent("quarantined-test-weights"))
        XCTAssertThrowsError(try store.verifiedReceipt(digest: digest))
        XCTAssertEqual(try Data(contentsOf: receiptURL), originalReceiptBytes)
        try FileManager.default.removeItem(at: receiptURL)
        XCTAssertThrowsError(try store.verifiedReceipt(digest: digest), "An existing incomplete download cannot be treated as absent")
    }

    func testIndexReferencingAbsentShardCannotActivateOrVerify() throws {
        let store = try temporaryStore()
        let index = #"{"weight_map":{"layer":"model-00001-of-00002.safetensors"}}"#
        let (stage, receipt) = try makeStage(store, revision: "abcdef01", index: index)
        XCTAssertThrowsError(try store.activate(stagingDirectory: stage, receipt: receipt,
            verifiedAssetPaths: Set(receipt.assets.map(\.relativePath)), digest: syntheticDigest))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))

        // Represent older installations written before index validation.
        if !FileManager.default.fileExists(atPath: store.activeDirectory.path) {
            try store.writeReceipt(receipt, in: stage)
            try FileManager.default.moveItem(at: stage, to: store.activeDirectory)
        }
        XCTAssertThrowsError(try store.verifiedReceipt(digest: syntheticDigest))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.activeDirectory.path))
    }

    func testInterruptedPromotionRecoversExactPriorModelOnReopen() throws {
        let store = try temporaryStore()
        let (oldStage, prior) = try makeStage(store, revision: "abcdef01")
        try store.activate(stagingDirectory: oldStage, receipt: prior,
            verifiedAssetPaths: Set(prior.assets.map(\.relativePath)), digest: syntheticDigest)
        let (nextStage, next) = try makeStage(store, revision: "abcdef02")
        try store.writeReceipt(next, in: nextStage)
        let replacement = store.root.appendingPathComponent("replacement-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: store.activeDirectory, to: replacement)

        let reopened = LocalModelStore(root: store.root)
        XCTAssertEqual(try reopened.verifiedReceipt(digest: syntheticDigest), prior)
        XCTAssertTrue(FileManager.default.fileExists(atPath: nextStage.path))
        XCTAssertNotEqual(try reopened.receipt(), next)
    }

    func testCatalogRejectsNestedWeightsAndIncompleteNumberedShards() throws {
        let descriptor = LocalModelDescriptor.qwen25HalfB
        let names = ["nested/model.safetensors", "model-00002-of-00002.safetensors"]
        for path in names {
            var entries = requiredEntries()
            entries[1] = HuggingFaceTreeEntry(path: path, type: "file", size: 10, lfs: lfs("a"))
            entries.append(HuggingFaceTreeEntry(path: LocalModelReceiptValidator.weightIndex, type: "file", size: 10, lfs: lfs("a")))
            XCTAssertThrowsError(try LocalModelManifestBuilder.plan(descriptor: descriptor, revision: String(repeating: "a", count: 40), entries: entries), path)
        }
    }

    func testIndexedShardsRequireExactVerifiedSetAndUnambiguousJSON() throws {
        let store = try temporaryStore()
        let weights = ["model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors"]
        let good = #"{"metadata":{"total_size":42},"weight_map":{"a:\"b":"model-00001-of-00002.safetensors","c":"model-00002-of-00002.safetensors"}}"#
        let invalid = [
            #"{"weight_map":{"a":"../model-00001-of-00002.safetensors","c":"model-00002-of-00002.safetensors"}}"#,
            #"{"weight_map":{"a":"model-00001-of-00002.safetensors","c":true}}"#,
            #"{"weight_map":{"a":"model-00001-of-00002.safetensors","a":"model-00001-of-00002.safetensors","c":"model-00002-of-00002.safetensors"}}"#,
            #"{"weight_map":{"a":"model-00001-of-00002.safetensors","\u0061":"model-00001-of-00002.safetensors","c":"model-00002-of-00002.safetensors"}}"#,
            #"{"weight_map":{"a":"model-00001-of-00002.safetensors"}}"#,
            #"{"weight_map":{}}"#,
            #"{"weight_map":"#
        ]
        for index in invalid {
            let (stage, receipt) = try makeStage(store, revision: "abcdef01", index: index, weights: weights)
            XCTAssertThrowsError(try install(store, stage, receipt)) {
                XCTAssertEqual($0 as? LocalModelValidationError, .invalidWeightIndex)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
            XCTAssertNil(try store.verifiedReceipt(digest: syntheticDigest))
        }

        let (stage, receipt) = try makeStage(store, revision: "abcdef01", index: good, weights: weights)
        var paths = Set(receipt.assets.map(\.relativePath))
        paths.remove(weights[0])
        XCTAssertThrowsError(try store.activate(stagingDirectory: stage, receipt: receipt,
            verifiedAssetPaths: paths, digest: syntheticDigest)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .unverifiedAssets)
        }
        let shard = try store.fileURL(relativePath: weights[0], in: stage)
        let original = try Data(contentsOf: shard)
        try Data(repeating: 255, count: original.count).write(to: shard)
        XCTAssertThrowsError(try install(store, stage, receipt)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .assetDigestMismatch)
        }
        try original.write(to: shard)
        try install(store, stage, receipt)
        XCTAssertEqual(try store.verifiedReceipt(digest: syntheticDigest), receipt)
    }

    func testReopenWithCorruptOrAmbiguousBackupsLeavesEveryInstallationAlone() throws {
        let store = try temporaryStore()
        let (stage, receipt) = try makeStage(store, revision: "abcdef01")
        try install(store, stage, receipt)
        let backup = store.root.appendingPathComponent("replacement-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: store.activeDirectory, to: backup)
        let weights = backup.appendingPathComponent("model.safetensors")
        let original = try Data(contentsOf: weights)
        try Data(repeating: 1, count: original.count).write(to: weights)
        let reopened = LocalModelStore(root: store.root)
        XCTAssertThrowsError(try reopened.verifiedReceipt(digest: syntheticDigest)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .assetDigestMismatch)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: weights.path))
        try original.write(to: weights)
        let second = store.root.appendingPathComponent("replacement-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: backup, to: second)
        XCTAssertThrowsError(try reopened.verifiedReceipt(digest: syntheticDigest)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .promotionConflict)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: reopened.activeDirectory.path))
        for pending in [backup, second] {
            XCTAssertEqual(try Data(contentsOf: pending.appendingPathComponent("model.safetensors")), original)
        }
    }

    func testCancellationDuringStagingDigestKeepsTheActiveAndStagedBytes() async throws {
        let store = try temporaryStore()
        let (priorStage, prior) = try makeStage(store, revision: "abcdef01")
        try install(store, priorStage, prior)
        let (stage, next) = try makeStage(store, revision: "abcdef02")
        let root = store.root
        let attempt = Task {
            try LocalModelStore(root: root).activate(stagingDirectory: stage, receipt: next,
                verifiedAssetPaths: Set(next.assets.map(\.relativePath)), expecting: prior, digest: { url in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return TaskConversationDigest.sha256(try Data(contentsOf: url))
                })
        }
        do {
            try await attempt.value
            XCTFail("Cancellation must be observed before moving the active directory")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(try LocalModelStore(root: root).verifiedReceipt(digest: syntheticDigest), prior)
        XCTAssertEqual(try syntheticDigest(stage.appendingPathComponent("model.safetensors")),
                       next.assets.first { $0.relativePath == "model.safetensors" }?.sha256)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix("replacement-") })
    }

    func testCancellationWhileVerifyingBackupCannotPublishItPrematurely() async throws {
        let store = try temporaryStore()
        let (stage, prior) = try makeStage(store, revision: "abcdef01")
        try install(store, stage, prior)
        let root = store.root
        let backup = root.appendingPathComponent("replacement-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: store.activeDirectory, to: backup)

        let recovery = Task {
            try LocalModelStore(root: root).verifiedReceipt { url in
                withUnsafeCurrentTask { $0?.cancel() }
                return TaskConversationDigest.sha256(try Data(contentsOf: url))
            }
        }
        do {
            _ = try await recovery.value
            XCTFail("Cancelled verification must not publish a backup")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.activeDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(try LocalModelStore(root: root).verifiedReceipt(digest: syntheticDigest), prior)
    }

    func testCompetingInstallersRetainPreviousModelAndCannotReplaceWinner() async throws {
        let store = try temporaryStore()
        let (priorStage, prior) = try makeStage(store, revision: "abcdef01")
        try install(store, priorStage, prior)
        let installs = try ["abcdef02", "abcdef03"].map { try makeStage(store, revision: $0) }
        let root = store.root
        let outcomes = try await withThrowingTaskGroup(of: Bool.self) { group in
            for (stage, receipt) in installs {
                group.addTask {
                    let installer = LocalModelStore(root: root)
                    do {
                        try installer.activate(stagingDirectory: stage, receipt: receipt,
                            verifiedAssetPaths: Set(receipt.assets.map(\.relativePath)), expecting: prior, digest: {
                                TaskConversationDigest.sha256(try Data(contentsOf: $0))
                            })
                        return true
                    } catch LocalModelValidationError.promotionConflict {
                        return false
                    }
                }
            }
            var results = [Bool]()
            for try await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(outcomes.filter { $0 }.count, 1)
        XCTAssertEqual(outcomes.filter { !$0 }.count, 1)
        let reopened = LocalModelStore(root: root)
        let winner = try XCTUnwrap(reopened.verifiedReceipt(digest: syntheticDigest))
        XCTAssertTrue(installs.contains { $0.1 == winner })
        let loser = try XCTUnwrap(installs.first { $0.1 != winner }?.0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: loser.path))
        let backupName = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: root.path)
            .first { $0.hasPrefix("replacement-") })
        let backup = root.appendingPathComponent(backupName).appendingPathComponent("model.safetensors")
        XCTAssertEqual(try syntheticDigest(backup), prior.assets.first { $0.relativePath == "model.safetensors" }?.sha256)
        XCTAssertThrowsError(try reopened.removeActiveModel(expecting: prior))
        try reopened.removeActiveModel(expecting: winner)
        XCTAssertNil(try reopened.verifiedReceipt(digest: syntheticDigest))
        let retained = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: root.path)
            .first { $0.hasPrefix("retained-") })
        XCTAssertEqual(try syntheticDigest(root.appendingPathComponent(retained).appendingPathComponent("model.safetensors")),
                       prior.assets.first { $0.relativePath == "model.safetensors" }?.sha256)
    }

    func testExplicitRepairKeepsDamagedFilesAndRejectsAnInvalidReplacement() throws {
        let store = try temporaryStore()
        let (first, prior) = try makeStage(store, revision: "abcdef01")
        try install(store, first, prior)
        let weight = store.activeDirectory.appendingPathComponent("model.safetensors")
        let damaged = Data("synthetic weights for abcdef00".utf8)
        try damaged.write(to: weight)
        XCTAssertThrowsError(try store.verifiedReceipt(digest: syntheticDigest)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .assetDigestMismatch)
        }
        let target = try XCTUnwrap(store.repairTarget(digest: syntheticDigest))
        let (invalidStage, invalid) = try makeStage(store, revision: "abcdef02",
            index: #"{"weight_map":{"layer.weight":"absent.safetensors"}}"#)
        XCTAssertThrowsError(try store.activate(stagingDirectory: invalidStage, receipt: invalid,
            verifiedAssetPaths: Set(invalid.assets.map(\.relativePath)), repairing: target, digest: syntheticDigest)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .invalidWeightIndex)
        }
        XCTAssertEqual(try Data(contentsOf: weight), damaged)
        XCTAssertEqual(try store.repairTarget(digest: syntheticDigest), target)

        let (stage, next) = try makeStage(store, revision: "abcdef03")
        try store.activate(stagingDirectory: stage, receipt: next,
            verifiedAssetPaths: Set(next.assets.map(\.relativePath)), repairing: target, digest: syntheticDigest)

        let reopened = LocalModelStore(root: store.root)
        XCTAssertEqual(try reopened.verifiedReceipt(digest: syntheticDigest), next)
        XCTAssertNil(try reopened.repairTarget(digest: syntheticDigest))
        let retained = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: store.root.path)
            .first { $0.hasPrefix("retained-") })
        XCTAssertEqual(try Data(contentsOf: store.root.appendingPathComponent(retained)
            .appendingPathComponent("model.safetensors")), damaged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: invalidStage.path))
    }

    func testInterruptedRepairRestoresThePreviousVerifiedBackupAndKeepsBothOtherCopies() throws {
        let store = try temporaryStore()
        let (first, prior) = try makeStage(store, revision: "abcdef01")
        try install(store, first, prior)
        let (second, broken) = try makeStage(store, revision: "abcdef02")
        try store.activate(stagingDirectory: second, receipt: broken,
            verifiedAssetPaths: Set(broken.assets.map(\.relativePath)), expecting: prior, digest: syntheticDigest)
        let receiptURL = store.activeDirectory.appendingPathComponent(LocalModelStore.receiptFileName)
        let brokenJSON = Data("{broken".utf8)
        try brokenJSON.write(to: receiptURL)
        let target = try XCTUnwrap(store.repairTarget(digest: syntheticDigest))
        let (stage, next) = try makeStage(store, revision: "abcdef03")
        let interrupted = LocalModelStore(root: store.root, fileManager: RepairPromotionFault())
        XCTAssertThrowsError(try interrupted.activate(stagingDirectory: stage, receipt: next,
            verifiedAssetPaths: Set(next.assets.map(\.relativePath)), repairing: target, digest: syntheticDigest))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.activeDirectory.path))

        let reopened = LocalModelStore(root: store.root)
        XCTAssertEqual(try reopened.verifiedReceipt(digest: syntheticDigest), prior)
        let retained = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: store.root.path)
            .first { $0.hasPrefix("retained-") })
        XCTAssertEqual(try Data(contentsOf: store.root.appendingPathComponent(retained)
            .appendingPathComponent(LocalModelStore.receiptFileName)), brokenJSON)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
    }

    func testRepairRejectsStaleSelectionAfterAnotherInstallerWins() throws {
        let store = try temporaryStore()
        let (stage, prior) = try makeStage(store, revision: "abcdef01")
        try install(store, stage, prior)
        let weight = store.activeDirectory.appendingPathComponent("model.safetensors")
        try FileManager.default.removeItem(at: weight)
        let target = try XCTUnwrap(store.repairTarget(digest: syntheticDigest))
        let (first, winner) = try makeStage(store, revision: "abcdef02")
        let (second, stale) = try makeStage(store, revision: "abcdef03")
        try store.activate(stagingDirectory: first, receipt: winner,
            verifiedAssetPaths: Set(winner.assets.map(\.relativePath)), repairing: target, digest: syntheticDigest)
        XCTAssertThrowsError(try LocalModelStore(root: store.root).activate(stagingDirectory: second, receipt: stale,
            verifiedAssetPaths: Set(stale.assets.map(\.relativePath)), repairing: target, digest: syntheticDigest)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .promotionConflict)
        }
        XCTAssertEqual(try store.verifiedReceipt(digest: syntheticDigest), winner)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testCancelledRepairKeepsTheDamagedInstallationAndStaging() async throws {
        let store = try temporaryStore()
        // An interrupted previous install left a damaged backup and no active model.
        let backup = store.root.appendingPathComponent("replacement-\(UUID())")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        let target = try XCTUnwrap(store.repairTarget(digest: syntheticDigest))
        let (stage, next) = try makeStage(store, revision: "abcdef02")
        let root = store.root
        let attempt = Task {
            try LocalModelStore(root: root).activate(stagingDirectory: stage, receipt: next,
                verifiedAssetPaths: Set(next.assets.map(\.relativePath)), repairing: target, digest: { url in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return TaskConversationDigest.sha256(try Data(contentsOf: url))
                })
        }
        do {
            try await attempt.value
            XCTFail("Cancelled repair must leave the damaged backup in place")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
        XCTAssertEqual(try store.repairTarget(digest: syntheticDigest), target)
        try store.activate(stagingDirectory: stage, receipt: next,
            verifiedAssetPaths: Set(next.assets.map(\.relativePath)), repairing: target, digest: syntheticDigest)
        XCTAssertEqual(try store.verifiedReceipt(digest: syntheticDigest), next)
    }

    private func install(_ store: LocalModelStore, _ staging: URL, _ receipt: LocalModelReceipt) throws {
        try store.activate(stagingDirectory: staging, receipt: receipt,
            verifiedAssetPaths: Set(receipt.assets.map(\.relativePath)), digest: syntheticDigest)
    }

    func testCatalogInstallationsHaveIndependentReceiptsAndDeletion() throws {
        let root = try temporaryStore().root
        let standard = try LocalModelStore(applicationRoot: root, descriptor: .qwen25HalfB)
        let larger = try LocalModelStore(applicationRoot: root, descriptor: .qwen25OneAndHalfB)
        XCTAssertEqual(standard.root.path, root.path)
        XCTAssertNotEqual(standard.activeDirectory, larger.activeDirectory)

        let (stage, original) = try makeStage(standard, revision: "abcdef0123")
        try standard.activate(stagingDirectory: stage, receipt: original,
                              verifiedAssetPaths: Set(original.assets.map(\.relativePath)), digest: syntheticDigest)
        let (secondStage, second) = try makeStage(larger, revision: "abcdef0124")
        XCTAssertThrowsError(try larger.activate(stagingDirectory: secondStage, receipt: original,
                                                 verifiedAssetPaths: Set(original.assets.map(\.relativePath)),
                                                 digest: syntheticDigest)) {
            XCTAssertEqual($0 as? LocalModelValidationError, .unexpectedAssetSet)
        }
        XCTAssertNil(try larger.verifiedReceipt(digest: syntheticDigest))
        try larger.activate(stagingDirectory: secondStage, receipt: second,
                            verifiedAssetPaths: Set(second.assets.map(\.relativePath)), digest: syntheticDigest)
        XCTAssertEqual(try standard.verifiedReceipt(digest: syntheticDigest), original)
        XCTAssertEqual(try larger.verifiedReceipt(digest: syntheticDigest), second)
        try larger.removeActiveModel(expecting: second)
        XCTAssertNil(try larger.verifiedReceipt(digest: syntheticDigest))
        XCTAssertEqual(try standard.verifiedReceipt(digest: syntheticDigest), original)

        try FileManager.default.removeItem(at: larger.root)
        try FileManager.default.createSymbolicLink(at: larger.root, withDestinationURL: standard.root)
        XCTAssertThrowsError(try LocalModelStore(applicationRoot: root, descriptor: .qwen25OneAndHalfB))
    }

    private func temporaryStore() throws -> LocalModelStore {
        let root = try canonicalTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return LocalModelStore(root: root)
    }

    private func makeStage(_ store: LocalModelStore, revision: String, index: String? = nil,
                           weights: [String] = ["model.safetensors"]) throws -> (URL, LocalModelReceipt) {
        let stage = try store.prepareStagingDirectory()
        var files = ["config.json": "{}", "tokenizer.json": "{}", "tokenizer_config.json": "{}"]
        for name in weights { files[name] = "synthetic weights for " + revision }
        if let index { files["model.safetensors.index.json"] = index }
        let assets = try files.sorted { $0.key < $1.key }.map { path, text in
            let data = Data(text.utf8)
            let url = try store.fileURL(relativePath: path, in: stage)
            try data.write(to: url)
            return LocalModelAsset(relativePath: path, byteCount: Int64(data.count), sha256: TaskConversationDigest.sha256(data))
        }
        let descriptor = store.descriptor
        return (stage, LocalModelReceipt(descriptorID: descriptor.id, repository: descriptor.repository,
            revision: revision, assets: assets, verifiedAt: Date(timeIntervalSinceReferenceDate: 1)))
    }

    private func syntheticDigest(_ url: URL) throws -> String {
        TaskConversationDigest.sha256(try Data(contentsOf: url))
    }

    private func validReceipt() -> LocalModelReceipt {
        LocalModelReceipt(
            descriptorID: LocalModelDescriptor.qwen25HalfB.id,
            repository: LocalModelDescriptor.qwen25HalfB.repository,
            revision: "abcdef0123456789",
            assets: requiredEntries().map { entry in
                let size = entry.lfs!.size
                return LocalModelAsset(relativePath: entry.path, byteCount: size,
                    sha256: TaskConversationDigest.sha256(Data(repeating: 1, count: Int(size))))
            },
            verifiedAt: Date(timeIntervalSinceReferenceDate: 10)
        )
    }

    private func requiredEntries() -> [HuggingFaceTreeEntry] {
        [
            HuggingFaceTreeEntry(path: "config.json", type: "file", size: 3, lfs: lfs("a")),
            HuggingFaceTreeEntry(path: "model.safetensors", type: "file", size: 5, lfs: lfs("b")),
            HuggingFaceTreeEntry(path: "tokenizer.json", type: "file", size: 7, lfs: lfs("c")),
            HuggingFaceTreeEntry(path: "tokenizer_config.json", type: "file", size: 9, lfs: lfs("d")),
        ]
    }

    private func lfs(_ character: Character) -> HuggingFaceTreeEntry.LFS {
        .init(oid: String(repeating: character, count: 64), size: 3)
    }
}


private final class RepairPromotionFault: FileManager, @unchecked Sendable {
    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if dstURL.lastPathComponent == "active" {
            throw CocoaError(.fileWriteUnknown)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}
