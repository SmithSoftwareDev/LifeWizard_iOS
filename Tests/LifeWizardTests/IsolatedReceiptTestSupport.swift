import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import LifeWizard

/// Canonicalize ONLY the existing test process's temporary root. Foundation can
/// retain macOS's /var alias even after resolvingSymlinksInPath(). Never use this
/// helper to resolve an application receipt path or a fixture's injected links.
func canonicalTestTemporaryDirectory() throws -> URL {
    let temporary = FileManager.default.temporaryDirectory.path
    guard let resolved = temporary.withCString({ realpath($0, nil) }) else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { free(resolved) }
    let root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    var ancestor = root
    while ancestor.path != "/" {
        let attributes = try FileManager.default.attributesOfItem(atPath: ancestor.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw MainSubmissionRecoveryError.unsafePath
        }
        ancestor.deleteLastPathComponent()
    }
    return root
}

extension XCTestCase {
    /// Never share production Application Support receipts between test cases.
    @MainActor
    func isolatedMainReceiptStore() throws -> MainSubmissionReceiptStore {
        let directory = try canonicalTestTemporaryDirectory()
            .appendingPathComponent("LW028-ReceiptTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return MainSubmissionReceiptStore(directory: directory, scopeID: UUID())
    }
}

@MainActor
final class ReceiptFixturePathTests: XCTestCase {
    private func receipt(scope: UUID) -> MainSubmissionReceipt {
        MainSubmissionReceipt(scopeID: scope, originalText: "  Synthetic recoverable draft\n",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    private func assertUnsafeOperations(_ store: MainSubmissionReceiptStore, original: MainSubmissionReceipt,
                                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try store.read(), file: file, line: line) {
            XCTAssertEqual($0 as? MainSubmissionRecoveryError, .unsafePath, file: file, line: line)
        }
        var replacement = original
        replacement.phase = .started
        XCTAssertThrowsError(try store.replace(replacement, expecting: original), file: file, line: line) {
            XCTAssertEqual($0 as? MainSubmissionRecoveryError, .unsafePath, file: file, line: line)
        }
        XCTAssertThrowsError(try store.removeReturned(original), file: file, line: line) {
            XCTAssertEqual($0 as? MainSubmissionRecoveryError, .unsafePath, file: file, line: line)
        }
    }

    func testReceiptLifecyclePreservesLocationBytesAndIdentityAcrossReopen() throws {
        let store = try isolatedMainReceiptStore()
        let directory = store.url.deletingLastPathComponent()
        let expectedURL = directory.appendingPathComponent("LifeWizardMainSubmissionReceipt.json")
        XCTAssertEqual(store.url, expectedURL)
        XCTAssertNil(try store.read())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])

        let prepared = receipt(scope: store.scopeID)
        try store.replace(prepared, expecting: nil)
        let originalBytes = try Data(contentsOf: expectedURL)
        XCTAssertEqual(try JSONDecoder().decode(MainSubmissionReceipt.self, from: originalBytes), prepared)
        XCTAssertEqual(try store.read(), prepared)
        // An unresolved receipt cannot be removed merely to restore usability.
        XCTAssertThrowsError(try store.removeReturned(prepared)) {
            XCTAssertEqual($0 as? MainSubmissionRecoveryError, .conflict)
        }
        XCTAssertEqual(try Data(contentsOf: expectedURL), originalBytes)

        let reopened = MainSubmissionReceiptStore(directory: directory, scopeID: store.scopeID)
        XCTAssertEqual(reopened.url, expectedURL)
        XCTAssertEqual(try reopened.read(), prepared)
        XCTAssertEqual(try Data(contentsOf: expectedURL), originalBytes)
        var returned = prepared
        returned.phase = .returned
        returned.interpretationMode = .onDevice
        try reopened.replace(returned, expecting: prepared)
        let replacedBytes = try Data(contentsOf: expectedURL)
        XCTAssertEqual(try JSONDecoder().decode(MainSubmissionReceipt.self, from: replacedBytes), returned)
        XCTAssertEqual(returned.attemptID, prepared.attemptID)
        XCTAssertEqual(returned.messageID, prepared.messageID)
        XCTAssertEqual(returned.originalText, prepared.originalText)
        XCTAssertEqual(try store.read(), returned)

        // Failed compare/scope checks must not rewrite an existing receipt.
        XCTAssertThrowsError(try reopened.replace(prepared, expecting: nil)) {
            XCTAssertEqual($0 as? MainSubmissionRecoveryError, .conflict)
        }
        let wrongScope = MainSubmissionReceiptStore(directory: directory, scopeID: UUID())
        XCTAssertThrowsError(try wrongScope.read()) {
            XCTAssertEqual($0 as? MainSubmissionRecoveryError, .invalidReceipt)
        }
        XCTAssertEqual(try Data(contentsOf: expectedURL), replacedBytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [expectedURL.lastPathComponent])

        let reconstructed = MainSubmissionReceiptStore(directory: directory, scopeID: store.scopeID)
        XCTAssertEqual(try reconstructed.read(), returned)
        try reconstructed.removeReturned(returned)
        XCTAssertNil(try store.read())
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedURL.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testDirectorySymlinksAtDifferentAncestorDepthsCannotAccessExistingReceipt() throws {
        for nested in [false, true] {
            let fixture = try isolatedMainReceiptStore()
            let root = fixture.url.deletingLastPathComponent()
            let target = root.appendingPathComponent("target", isDirectory: true)
            let directory = nested ? target.appendingPathComponent("child", isDirectory: true) : target
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let safe = MainSubmissionReceiptStore(directory: directory, scopeID: fixture.scopeID)
            var saved = receipt(scope: safe.scopeID); saved.phase = .returned
            try safe.replace(saved, expecting: nil)
            XCTAssertEqual(try safe.read(), saved) // Same-scope legitimate positive control.
            let bytes = try Data(contentsOf: safe.url)
            let alias = root.appendingPathComponent("alias", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
            let unsafeDirectory = nested ? alias.appendingPathComponent("child", isDirectory: true) : alias
            let unsafe = MainSubmissionReceiptStore(directory: unsafeDirectory, scopeID: safe.scopeID)
            assertUnsafeOperations(unsafe, original: saved)
            XCTAssertEqual(try Data(contentsOf: safe.url), bytes)
            XCTAssertEqual(try safe.read(), saved)
            let metadata = try FileManager.default.attributesOfItem(atPath: alias.path)
            XCTAssertEqual(metadata[.type] as? FileAttributeType, .typeSymbolicLink)
        }
    }

    func testReceiptFilenameSymlinkAndDanglingSymlinkCannotReadWriteOrRemove() throws {
        for targetExists in [false, true] {
            let target = try isolatedMainReceiptStore()
            let root = target.url.deletingLastPathComponent()
            var saved = receipt(scope: target.scopeID); saved.phase = .returned
            var originalBytes: Data?
            if targetExists {
                try target.replace(saved, expecting: nil)
                XCTAssertEqual(try target.read(), saved)
                originalBytes = try Data(contentsOf: target.url)
            } else { XCTAssertNil(try target.read()) }
            let directory = root.appendingPathComponent("leaf", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let unsafe = MainSubmissionReceiptStore(directory: directory, scopeID: target.scopeID)
            try FileManager.default.createSymbolicLink(at: unsafe.url, withDestinationURL: target.url)
            assertUnsafeOperations(unsafe, original: saved)
            let metadata = try FileManager.default.attributesOfItem(atPath: unsafe.url.path)
            XCTAssertEqual(metadata[.type] as? FileAttributeType, .typeSymbolicLink)
            if let originalBytes {
                XCTAssertEqual(try Data(contentsOf: target.url), originalBytes)
                XCTAssertEqual(try target.read(), saved)
            } else { XCTAssertFalse(FileManager.default.fileExists(atPath: target.url.path)) }
        }
    }

    func testLiteralDotAndParentTraversalCannotReachExistingReceipt() throws {
        let fixture = try isolatedMainReceiptStore()
        let root = fixture.url.deletingLastPathComponent()
        let target = root.appendingPathComponent("target", isDirectory: true)
        let child = root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let safe = MainSubmissionReceiptStore(directory: target, scopeID: fixture.scopeID)
        var saved = receipt(scope: safe.scopeID); saved.phase = .returned
        try safe.replace(saved, expecting: nil)
        let bytes = try Data(contentsOf: safe.url)
        for (raw, component) in [(root.path + "/./target", "."), (child.path + "/../target", "..")] {
            // Do not canonicalize this untrusted path before the production guard.
            let directory = URL(fileURLWithPath: raw, isDirectory: true)
            let unsafe = MainSubmissionReceiptStore(directory: directory, scopeID: safe.scopeID)
            XCTAssertTrue(unsafe.url.pathComponents.contains(component), "The test must preserve the literal unsafe component")
            assertUnsafeOperations(unsafe, original: saved)
            XCTAssertEqual(try Data(contentsOf: safe.url), bytes)
            XCTAssertEqual(try safe.read(), saved)
        }
    }

    func testSystemVarLinkAllowsMissingAndExistingReceiptButRejectsNestedRedirects() throws {
        let fixture = try isolatedMainReceiptStore()
        let root = fixture.url.deletingLastPathComponent()
        let fm = FileManager.default
        let physical = root.appendingPathComponent("private/var", isDirectory: true)
        let support = physical.appendingPathComponent("Library/Application Support", isDirectory: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        let components = ["/", "var", "Library", "Application Support", "LifeWizard", fixture.url.lastPathComponent]
        let link = root.appendingPathComponent("var")
        for destination in ["private/var", "/private/var"] {
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: destination)
            try MainSubmissionReceiptStore.validatePath(components, fromFilesystemRoot: root)
            try fm.removeItem(at: link)
        }
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "private/var")
        let store = MainSubmissionRecoverySession.applicationStore(applicationSupport: support)
        let saved = receipt(scope: store.scopeID)
        try store.replace(saved, expecting: nil)
        let bytes = try Data(contentsOf: store.url)
        try MainSubmissionReceiptStore.validatePath(components, fromFilesystemRoot: root)
        let applicationDirectory = store.url.deletingLastPathComponent()
        let moved = support.appendingPathComponent("moved")
        try fm.moveItem(at: applicationDirectory, to: moved)
        try fm.createSymbolicLink(at: applicationDirectory, withDestinationURL: moved)
        XCTAssertThrowsError(try MainSubmissionReceiptStore.validatePath(components, fromFilesystemRoot: root)) {
            XCTAssertEqual($0 as? MainSubmissionRecoveryError, .unsafePath)
        }
        XCTAssertThrowsError(try store.read())
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(store.url.lastPathComponent)), bytes)
    }

    func testSystemVarLinkRejectsWrongTargetAndIndirectPrivateDirectory() throws {
        let fixture = try isolatedMainReceiptStore()
        let root = fixture.url.deletingLastPathComponent()
        let fm = FileManager.default
        let parts = ["/", "var", "Library", fixture.url.lastPathComponent]
        let link = root.appendingPathComponent("var")
        for destination in ["somewhere", "private/../private/var", "/private/var/other"] {
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: destination)
            XCTAssertThrowsError(try MainSubmissionReceiptStore.validatePath(parts, fromFilesystemRoot: root)) {
                XCTAssertEqual($0 as? MainSubmissionRecoveryError, .unsafePath)
            }
            try fm.removeItem(at: link)
        }
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "private/var")
        XCTAssertThrowsError(try MainSubmissionReceiptStore.validatePath(parts, fromFilesystemRoot: root),
                             "A missing system-link destination is not an absent receipt")
        let elsewhere = root.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: elsewhere.appendingPathComponent("var"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appendingPathComponent("private"), withDestinationURL: elsewhere)
        XCTAssertThrowsError(try MainSubmissionReceiptStore.validatePath(parts, fromFilesystemRoot: root)) {
            XCTAssertEqual($0 as? MainSubmissionRecoveryError, .unsafePath)
        }
    }

    func testAppOwnedVarWithSameNameAndDestinationStillBlocksWrites() throws {
        let fixture = try isolatedMainReceiptStore()
        let root = fixture.url.deletingLastPathComponent()
        let fm = FileManager.default
        let target = root.appendingPathComponent("private/var", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("var")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "private/var")
        let unsafe = MainSubmissionRecoverySession.applicationStore(applicationSupport: link)
        let saved = receipt(scope: unsafe.scopeID)
        XCTAssertThrowsError(try unsafe.replace(saved, expecting: nil)) {
            XCTAssertEqual($0 as? MainSubmissionRecoveryError, .unsafePath)
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    func testRealpathTemporaryRootSupportsExactReceiptRoundTrip() throws {
        let store = try isolatedMainReceiptStore()
        let receipt = MainSubmissionReceipt(scopeID: store.scopeID,
            originalText: "Synthetic recoverable input", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertNil(try store.read())
        try store.replace(receipt, expecting: nil)
        XCTAssertEqual(try store.read(), receipt)
        var ancestor = store.url.deletingLastPathComponent()
        while ancestor.path != "/" {
            let attributes = try FileManager.default.attributesOfItem(atPath: ancestor.path)
            XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory)
            ancestor.deleteLastPathComponent()
        }
    }

    func testCanonicalRootDoesNotBypassInjectedAncestorOrReceiptSymlinks() throws {
        let store = try isolatedMainReceiptStore()
        let root = store.url.deletingLastPathComponent()
        let external = root.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("redirected")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        let redirected = MainSubmissionReceiptStore(directory: link, scopeID: UUID())
        XCTAssertThrowsError(try redirected.read()) {
            XCTAssertEqual($0 as? MainSubmissionRecoveryError, .unsafePath)
        }
        let target = external.appendingPathComponent("private.json")
        let bytes = Data("Synthetic unchanged bytes".utf8)
        try bytes.write(to: target)
        try FileManager.default.createSymbolicLink(at: store.url, withDestinationURL: target)
        XCTAssertThrowsError(try store.read()) {
            XCTAssertEqual($0 as? MainSubmissionRecoveryError, .unsafePath)
        }
        let receipt = MainSubmissionReceipt(scopeID: store.scopeID,
            originalText: "Synthetic blocked input", createdAt: Date())
        XCTAssertThrowsError(try store.replace(receipt, expecting: nil))
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: redirected.url.path))
    }
}
