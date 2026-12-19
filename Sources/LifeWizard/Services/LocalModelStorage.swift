import Foundation

struct LocalModelRepairTarget: Equatable, Sendable {
    fileprivate let directory: URL
    fileprivate let device: UInt64
    fileprivate let inode: UInt64
    fileprivate let modifiedAt: Date
}

/// Filesystem boundary for disposable model weights. It never receives task,
/// conversation, reminder, or SwiftData URLs.
struct LocalModelStore {
    // Serialize publication and recovery across store instances. Production
    // calls these operations, including digest reads, on the model actor.
    private static let installationLock = NSLock()
    static let receiptFileName = "LifeWizardLocalModelReceipt.json"

    let root: URL
    let descriptor: LocalModelDescriptor
    private let fileManager: FileManager

    init(root: URL, descriptor: LocalModelDescriptor = .qwen25HalfB, fileManager: FileManager = .default) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.descriptor = descriptor
        self.fileManager = fileManager
    }

    /// Keep the original storage path for existing 0.5B installations.
    init(applicationRoot: URL, descriptor: LocalModelDescriptor, fileManager: FileManager = .default) throws {
        guard LocalModelDescriptor.available.contains(descriptor) else { throw LocalModelValidationError.invalidAssetPath }
        let canonicalParent = applicationRoot.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        let base = canonicalParent.appendingPathComponent(applicationRoot.lastPathComponent, isDirectory: true)
        let path = descriptor == .qwen25HalfB ? base : base.appendingPathComponent(descriptor.id, isDirectory: true)
        for component in [base, path] {
            guard component.resolvingSymlinksInPath().path == component.path,
                  (try? fileManager.destinationOfSymbolicLink(atPath: component.path)) == nil else {
                throw LocalModelValidationError.invalidAssetPath
            }
        }
        self.init(root: path, descriptor: descriptor, fileManager: fileManager)
    }

    static func applicationSupportRoot(fileManager: FileManager = .default) throws -> URL {
        let base = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return base.appendingPathComponent("LifeWizardLocalModels", isDirectory: true)
    }

    var activeDirectory: URL { root.appendingPathComponent("active", isDirectory: true) }
    var stagingRoot: URL { root.appendingPathComponent("staging", isDirectory: true) }

    func prepareStagingDirectory() throws -> URL {
        try validateOwnedPath(stagingRoot)
        try makeExcludedDirectory(root)
        try makeExcludedDirectory(stagingRoot)
        let directory = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try makeExcludedDirectory(directory)
        return directory
    }

    func writeReceipt(_ receipt: LocalModelReceipt, in directory: URL) throws {
        try validateModelDirectory(directory)
        try LocalModelReceiptValidator.validate(receipt)
        let data = try JSONEncoder().encode(receipt)
        let url = directory.appendingPathComponent(Self.receiptFileName)
        try validateOwnedPath(url)
        try data.write(to: url, options: .atomic)
    }

    func receipt() throws -> LocalModelReceipt? {
        try Self.installationLock.withLock { try readReceipt(in: activeDirectory) }
    }

    private func readReceipt(in directory: URL) throws -> LocalModelReceipt? {
        let url = directory.appendingPathComponent(Self.receiptFileName)
        try validateOwnedPath(url)
        do {
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.intValue, (1...65_536).contains(size) else {
                throw LocalModelValidationError.unexpectedAssetSet
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        let data = try Data(contentsOf: url)
        guard data.count <= 65_536 else { throw LocalModelValidationError.unexpectedAssetSet }
        let receipt = try JSONDecoder().decode(LocalModelReceipt.self, from: data)
        try LocalModelReceiptValidator.validate(receipt)
        return receipt
    }

    /// Verify the same active directory the native loader will enumerate.
    /// An absent download and an existing but incomplete installation differ.
    func verifiedReceipt(digest: (URL) throws -> String) throws -> LocalModelReceipt? {
        try Self.installationLock.withLock {
            try Task.checkCancellation()
            if try directoryExists(activeDirectory) {
                return try verifyInstallation(in: activeDirectory, digest: digest)
            }

            let backups = try pendingReplacements()
            guard !backups.isEmpty else { return nil }
            guard backups.count == 1, let backup = backups.first else {
                throw LocalModelValidationError.promotionConflict
            }
            let receipt = try verifyInstallation(in: backup, digest: digest)
            try Task.checkCancellation()
            // Only restore into an absent slot. Keep staging separate so
            // opening the app never installs the uncommitted replacement.
            try fileManager.moveItem(at: backup, to: activeDirectory)
            return receipt
        }
    }

    /// Offer repair only for confirmed damage in the current installation
    /// or in the single interrupted-promotion backup. Access and path errors
    /// do not establish that a directory may be moved.
    func repairTarget(digest: (URL) throws -> String) throws -> LocalModelRepairTarget? {
        try Self.installationLock.withLock { try damagedInstallation(digest: digest) }
    }

    private func damagedInstallation(digest: (URL) throws -> String) throws -> LocalModelRepairTarget? {
        try Task.checkCancellation()
        let directory: URL
        if try directoryExists(activeDirectory) {
            directory = activeDirectory
        } else {
            let backups = try pendingReplacements()
            guard !backups.isEmpty else { return nil }
            guard backups.count == 1, let backup = backups.first else {
                throw LocalModelValidationError.promotionConflict
            }
            directory = backup
        }
        do {
            _ = try verifyInstallation(in: directory, digest: digest)
            return nil
        } catch is DecodingError {
            // Invalid receipt JSON is repairable alongside damaged assets.
        } catch let error as LocalModelValidationError {
            guard error != .invalidAssetPath, error != .promotionConflict else { throw error }
        }
        try Task.checkCancellation()
        let attributes = try fileManager.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let modifiedAt = attributes[.modificationDate] as? Date else {
            throw LocalModelValidationError.promotionConflict
        }
        return LocalModelRepairTarget(directory: directory, device: device.uint64Value,
                                      inode: inode.uint64Value, modifiedAt: modifiedAt)
    }

    private func verifyInstallation(in directory: URL, digest: (URL) throws -> String) throws -> LocalModelReceipt {
        guard try directoryExists(directory), let receipt = try readReceipt(in: directory) else {
            throw LocalModelValidationError.unexpectedAssetSet
        }
        try verifyAssets(in: directory, receipt: receipt, includesReceipt: true, digest: digest)
        return receipt
    }

    private func verifyAssets(in directory: URL, receipt: LocalModelReceipt,
                              includesReceipt: Bool, digest: (URL) throws -> String) throws {
        guard receipt.descriptorID == descriptor.id, receipt.repository == descriptor.repository else {
            throw LocalModelValidationError.unexpectedAssetSet
        }
        _ = try LocalModelLoadBudget.requiredBytes(for: receipt)
        var expected = Set(receipt.assets.map(\.relativePath))
        if includesReceipt { expected.insert(Self.receiptFileName) }
        let names = try fileManager.contentsOfDirectory(atPath: directory.path)
        for name in names {
            try Task.checkCancellation()
            let file = directory.appendingPathComponent(name)
            try validateOwnedPath(file)
            let attributes = try fileManager.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular, expected.contains(name) else {
                throw LocalModelValidationError.unexpectedAssetSet
            }
        }
        guard Set(names) == expected else { throw LocalModelValidationError.unexpectedAssetSet }

        for asset in receipt.assets {
            try Task.checkCancellation()
            let url = directory.appendingPathComponent(asset.relativePath)
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            guard (attributes[.size] as? NSNumber)?.int64Value == asset.byteCount else {
                throw LocalModelValidationError.invalidByteCount
            }
            guard try digest(url) == asset.sha256.lowercased() else {
                throw LocalModelValidationError.assetDigestMismatch
            }
        }
        try Task.checkCancellation()
        try verifyWeightIndex(in: directory, receipt: receipt)
    }

    private func verifyWeightIndex(in directory: URL, receipt: LocalModelReceipt) throws {
        let name = LocalModelReceiptValidator.weightIndex
        guard let asset = receipt.assets.first(where: { $0.relativePath == name }) else { return }
        let maximumBytes = 2_097_152
        guard asset.byteCount <= maximumBytes else { throw LocalModelValidationError.invalidWeightIndex }
        let file = try FileHandle(forReadingFrom: directory.appendingPathComponent(name))
        defer { try? file.close() }
        guard let data = try file.read(upToCount: maximumBytes + 1), data.count == asset.byteCount,
              !data.contains(0), String(data: data, encoding: .utf8) != nil,
              let index = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              index.keys.allSatisfy({ $0 == "metadata" || $0 == "weight_map" }),
              let weights = index["weight_map"] as? [String: String],
              !weights.isEmpty, weights.keys.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              Self.jsonKeyCount(index) == Self.jsonColonCount(data),
              Set(weights.values) == Set(receipt.assets.map(\.relativePath).filter(LocalModelReceiptValidator.isWeightFile)) else {
            throw LocalModelValidationError.invalidWeightIndex
        }
    }

    // Foundation collapses duplicate object keys. In valid UTF-8 JSON each
    // unquoted colon introduces one member. Reject shadowed keys anywhere in
    // the index before trusting its decoded mapping.
    private static func jsonColonCount(_ data: Data) -> Int {
        var quoted = false
        var escaped = false
        var count = 0
        for byte in data {
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if byte == 58 && !quoted { count += 1 }
        }
        return count
    }

    private static func jsonKeyCount(_ value: Any) -> Int {
        if let object = value as? [String: Any] {
            return object.count + object.values.reduce(0) { $0 + jsonKeyCount($1) }
        }
        if let array = value as? [Any] {
            return array.reduce(0) { $0 + jsonKeyCount($1) }
        }
        return 0
    }

    /// Compare with the original active receipt so a stale installer cannot
    /// publish over a newer installation. Keep the prior bytes on either side
    /// of the rename boundary, including a move that succeeds then throws.
    func activate(
        stagingDirectory: URL,
        receipt: LocalModelReceipt,
        verifiedAssetPaths: Set<String>,
        expecting prior: LocalModelReceipt? = nil,
        repairing target: LocalModelRepairTarget? = nil,
        digest: (URL) throws -> String
    ) throws {
        try Self.installationLock.withLock {
            try Task.checkCancellation()
            try validateStagingDirectory(stagingDirectory)
            let hasActive = try directoryExists(activeDirectory)
            let backups = try pendingReplacements()
            if target == nil {
                guard hasActive == (prior != nil), try readReceipt(in: activeDirectory) == prior,
                      hasActive || backups.isEmpty else { throw LocalModelValidationError.promotionConflict }
            }
            guard verifiedAssetPaths == Set(receipt.assets.map(\.relativePath)) else {
                throw LocalModelValidationError.unverifiedAssets
            }
            for asset in receipt.assets {
                let url = try fileURL(for: asset, in: stagingDirectory)
                guard fileManager.fileExists(atPath: url.path) else { throw LocalModelValidationError.invalidByteCount }
            }
            let staged = try readReceipt(in: stagingDirectory)
            guard staged == nil || staged == receipt else { throw LocalModelValidationError.promotionConflict }
            try verifyAssets(in: stagingDirectory, receipt: receipt, includesReceipt: staged != nil, digest: digest)
            try Task.checkCancellation()
            if staged == nil { try writeReceipt(receipt, in: stagingDirectory) }
            try Task.checkCancellation()

            if let target {
                guard prior == nil, try damagedInstallation(digest: digest) == target else {
                    throw LocalModelValidationError.promotionConflict
                }
                try Task.checkCancellation()
                // Damaged bytes are retained outside automatic recovery.
                // Leave any previous verified backup eligible for recovery
                // if the process stops between these two moves.
                try retainReplacements([target.directory])
                try fileManager.moveItem(at: stagingDirectory, to: activeDirectory)
                return
            }

            // Older backups must not be mistaken for this promotion's
            // predecessor. Keep them under distinct, non-recovery names.
            try retainReplacements(backups)
            if hasActive {
                let backup = root.appendingPathComponent("replacement-\(UUID().uuidString)", isDirectory: true)
                try fileManager.moveItem(at: activeDirectory, to: backup)
            }
            try fileManager.moveItem(at: stagingDirectory, to: activeDirectory)
        }
    }

    func removeActiveModel(expecting receipt: LocalModelReceipt) throws {
        try Self.installationLock.withLock {
            try Task.checkCancellation()
            guard try readReceipt(in: activeDirectory) == receipt else {
                throw LocalModelValidationError.promotionConflict
            }
            // Explicit deletion must not implicitly resurrect an older model.
            try retainReplacements(pendingReplacements())
            try fileManager.removeItem(at: activeDirectory)
        }
    }

    private func pendingReplacements() throws -> [URL] {
        let names: [String]
        do { names = try fileManager.contentsOfDirectory(atPath: root.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        return try names.filter { $0.hasPrefix("replacement-") }.map { name in
            let url = root.appendingPathComponent(name, isDirectory: true)
            guard UUID(uuidString: String(name.dropFirst("replacement-".count))) != nil,
                  try directoryExists(url) else {
                throw LocalModelValidationError.promotionConflict
            }
            return url
        }
    }

    private func retainReplacements(_ backups: [URL]) throws {
        for backup in backups {
            let retained = root.appendingPathComponent("retained-\(UUID().uuidString)", isDirectory: true)
            try fileManager.moveItem(at: backup, to: retained)
        }
    }

    private func directoryExists(_ directory: URL) throws -> Bool {
        try validateOwnedPath(directory)
        do {
            let attributes = try fileManager.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw LocalModelValidationError.unexpectedAssetSet
            }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        }
    }

    func discardStagingDirectory(_ directory: URL) {
        guard (try? validateStagingDirectory(directory)) != nil,
              fileManager.fileExists(atPath: directory.path) else { return }
        try? fileManager.removeItem(at: directory)
    }

    func fileURL(for asset: LocalModelAsset, in directory: URL) throws -> URL {
        try fileURL(relativePath: asset.relativePath, in: directory)
    }

    /// Download planning has a path and expected size, but deliberately does
    /// not manufacture the verified digest required by LocalModelAsset.
    func fileURL(for asset: LocalModelDownloadAsset, in directory: URL) throws -> URL {
        try fileURL(relativePath: asset.relativePath, in: directory)
    }

    func fileURL(relativePath: String, in directory: URL) throws -> URL {
        try validateModelDirectory(directory)
        guard LocalModelReceiptValidator.isSafeRelativePath(relativePath) else {
            throw LocalModelValidationError.invalidAssetPath
        }
        let file = directory.appendingPathComponent(relativePath)
        try validateOwnedPath(file)
        return file
    }

    /// Reject aliases and existing symlink components before any I/O. This is
    /// an application ownership boundary, not protection against another
    /// process swapping filesystem components between validation and use.
    private func validateOwnedPath(_ url: URL) throws {
        let normalized = url.standardizedFileURL
        guard url.isFileURL, normalized.path.hasPrefix(root.path + "/"),
              normalized.resolvingSymlinksInPath().path == normalized.path,
              root.resolvingSymlinksInPath().path == root.path else {
            throw LocalModelValidationError.invalidAssetPath
        }
        var current = normalized
        while current.path != root.path {
            if (try? fileManager.destinationOfSymbolicLink(atPath: current.path)) != nil {
                throw LocalModelValidationError.invalidAssetPath
            }
            current.deleteLastPathComponent()
        }
    }

    private func validateStagingDirectory(_ directory: URL) throws {
        try validateOwnedPath(directory)
        guard directory.standardizedFileURL.deletingLastPathComponent().path == stagingRoot.path,
              UUID(uuidString: directory.lastPathComponent) != nil else {
            throw LocalModelValidationError.invalidAssetPath
        }
    }

    private func validateModelDirectory(_ directory: URL) throws {
        if directory.standardizedFileURL.path == activeDirectory.path {
            try validateOwnedPath(directory)
        } else {
            try validateStagingDirectory(directory)
        }
    }

    private func makeExcludedDirectory(_ directory: URL) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = directory
        try mutable.setResourceValues(values)
    }
}
