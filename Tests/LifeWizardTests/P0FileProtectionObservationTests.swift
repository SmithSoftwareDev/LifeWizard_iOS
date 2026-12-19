#if os(iOS)
import Foundation
import XCTest
@testable import LifeWizard

/// Measures protection metadata only on disposable synthetic files. The strict
/// A/B assertions validate the observer; this does not prove hardware encryption.
@MainActor
final class P0FileProtectionObservationTests: XCTestCase {
    func testSyntheticProtectionPoliciesRemainObservableAcrossAtomicReplacement() throws {
        let root = try canonicalTestTemporaryDirectory()
            .appendingPathComponent("P0-Protection-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }

        let protectedURL = root.appendingPathComponent("protected.bin")
        let explicitNoneURL = root.appendingPathComponent("explicit-none.bin")
        let setterURL = root.appendingPathComponent("setter-control.bin")
        let targets = [protectedURL, explicitNoneURL, setterURL]
        XCTAssertEqual(Set(targets.map(\.lastPathComponent)).count, 3)
        for url in targets { observe("before-create", url: url) }

        let first = Data("synthetic-protected-first".utf8)
        let replacement = Data("synthetic-protected-replacement".utf8)
        try first.write(to: protectedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        assertBytes(replacement: first, at: protectedURL, label: "protected-create")
        assertURLProtection(URLFileProtection.completeUntilFirstUserAuthentication, at: protectedURL, label: "protected-create")
        observe("protected-create", url: protectedURL)

        try replacement.write(to: protectedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        assertBytes(replacement: replacement, at: protectedURL, label: "protected-atomic-replace")
        assertURLProtection(URLFileProtection.completeUntilFirstUserAuthentication, at: protectedURL, label: "protected-atomic-replace")
        observe("protected-atomic-replace", url: protectedURL)

        let plain = Data("synthetic-plain-control".utf8)
        let noProtection = Data("synthetic-explicit-none-control".utf8)
        try plain.write(to: explicitNoneURL, options: .atomic)
        assertBytes(replacement: plain, at: explicitNoneURL, label: "plain-default-observation")
        observe("plain-default-observation", url: explicitNoneURL)
        // A plain write may inherit class C. Only this disposable control gets
        // the explicit no-protection option.
        try noProtection.write(to: explicitNoneURL, options: [.atomic, .noFileProtection])
        assertBytes(replacement: noProtection, at: explicitNoneURL, label: "explicit-no-protection-atomic-replace")
        assertURLProtection(URLFileProtection.none, at: explicitNoneURL, label: "explicit-no-protection-atomic-replace")
        observe("explicit-no-protection-atomic-replace", url: explicitNoneURL)

        // Compare creation and replacement on separate synthetic controls.
        let atomicCreate = root.appendingPathComponent("explicit-none-atomic-create.bin")
        try noProtection.write(to: atomicCreate, options: [.atomic, .noFileProtection])
        observe("explicit-no-protection-atomic-create", url: atomicCreate)

        let direct = root.appendingPathComponent("explicit-none-direct.bin")
        try noProtection.write(to: direct, options: [.noFileProtection])
        observe("explicit-no-protection-direct-create", url: direct)
        try replacement.write(to: direct, options: [.noFileProtection])
        observe("explicit-no-protection-direct-replace", url: direct)

        let setterBytes = Data("synthetic-setter-control".utf8)
        try setterBytes.write(to: setterURL, options: .atomic)
        assertBytes(replacement: setterBytes, at: setterURL, label: "setter-before")
        observe("setter-before", url: setterURL)
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: setterURL.path
            )
            print("LW_PROTECTION_SETTER basename=\(setterURL.lastPathComponent) outcome=returned")
        } catch {
            print("LW_PROTECTION_SETTER basename=\(setterURL.lastPathComponent) outcome=error domain=\((error as NSError).domain) code=\((error as NSError).code)")
        }
        assertBytes(replacement: setterBytes, at: setterURL, label: "setter-after")
        observe("setter-after", url: setterURL)
    }

    private func assertBytes(replacement expected: Data, at url: URL, label: String, file: StaticString = #filePath, line: UInt = #line) {
        do {
            let actual = try Data(contentsOf: url)
            XCTAssertEqual(actual, expected, "\(label): exact synthetic bytes", file: file, line: line)
            print("LW_PROTECTION_BYTES label=\(label) basename=\(url.lastPathComponent) count=\(actual.count) equal=\(actual == expected)")
        } catch {
            XCTFail("\(label): synthetic read failed domain=\((error as NSError).domain) code=\((error as NSError).code)", file: file, line: line)
        }
    }

    private func assertURLProtection(_ expected: URLFileProtection, at url: URL, label: String, file: StaticString = #filePath, line: UInt = #line) {
        do {
            var fresh = URL(fileURLWithPath: url.path)
            fresh.removeAllCachedResourceValues()
            let actual = try fresh.resourceValues(forKeys: [.fileProtectionKey]).fileProtection
            print("LW_PROTECTION_ASSERT label=\(label) basename=\(url.lastPathComponent) actual=\(String(describing: actual)) expected=\(expected.rawValue)")
            XCTAssertEqual(actual, expected, "\(label): URL protection must be observable", file: file, line: line)
        } catch {
            XCTFail("\(label): URL protection read failed domain=\((error as NSError).domain) code=\((error as NSError).code)", file: file, line: line)
        }
    }

    private func observe(_ label: String, url: URL) {
        let fm: String
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let raw = attrs[.protectionKey].map { String(describing: $0) } ?? "nil"
            let type = attrs[.type].map { String(describing: $0) } ?? "nil"
            let inode = attrs[.systemFileNumber].map { String(describing: $0) } ?? "nil"
            fm = "ok raw=\(raw) type=\(type) inode=\(inode)"
        } catch {
            let ns = error as NSError
            fm = "error domain=\(ns.domain) code=\(ns.code)"
        }

        let resource: String
        do {
            var fresh = URL(fileURLWithPath: url.path)
            fresh.removeAllCachedResourceValues()
            let value = try fresh.resourceValues(forKeys: [.fileProtectionKey]).fileProtection
            resource = "ok value=\(String(describing: value))"
        } catch {
            let ns = error as NSError
            resource = "error domain=\(ns.domain) code=\(ns.code)"
        }
        print("LW_PROTECTION_OBSERVATION label=\(label) basename=\(url.lastPathComponent) fileManager={\(fm)} url={\(resource)}")
    }


}
#endif
