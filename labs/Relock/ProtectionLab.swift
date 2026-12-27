// Standalone synthetic data-protection experiment. No app groups or background modes.
import Foundation
#if os(iOS)
import Darwin
import SwiftUI
import Combine
import UIKit
import CoreTransferable
import UniformTypeIdentifiers
#elseif canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum Policy: String, Codable {
    case a, c, unprotected, systemDefault, other, missing, error
    #if os(iOS)
    var options: Data.WritingOptions {
        switch self {
        case .a: return .completeFileProtection
        case .c: return .completeFileProtectionUntilFirstUserAuthentication
        case .unprotected: return .noFileProtection
        case .systemDefault: return []
        default: preconditionFailure("Invalid write policy")
        }
    }
    #endif
}

enum Fixture: String, Codable, CaseIterable {
    case aDirect, aAtomic, cDirect, cAtomic, noneDirect, noneAtomic, defaultToNone
    var atomic: Bool { self != .aDirect && self != .cDirect && self != .noneDirect }
    func requested(_ generation: Int) -> Policy {
        switch self {
        case .aDirect, .aAtomic: return .a
        case .cDirect, .cAtomic: return .c
        case .defaultToNone where generation == 1: return .systemDefault
        default: return .unprotected
        }
    }
    func bytes(_ generation: Int) -> Data {
        Data("Synthetic control \(rawValue) generation \(generation)\n".utf8)
    }
}

enum Access: String, Codable { case exact, mismatch, openError, readError, identityError, closeError }
struct Reading: Codable {
    let access: Access
    let code: Int32
    init(_ access: Access, _ code: Int32 = 0) { self.access = access; self.code = code }
    var denied: Bool { access == .openError && (code == EPERM || code == EACCES) }
}

func identity(_ s: stat) -> UInt64? {
    guard s.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
    return UInt64(s.st_ino)
}

// Never reuse a descriptor. Check the opened file against the path observation.
// The flag just after open is captured even on failure, after saving errno.
func freshRead(_ path: String, _ expected: Data, _ inode: UInt64?,
               afterOpen: () -> Void) -> Reading {
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    let code = errno
    afterOpen()
    guard fd >= 0 else { return Reading(.openError, code) }
    func check() -> Reading {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return Reading(.identityError, errno) }
        guard inode != nil, identity(info) == inode else { return Reading(.identityError) }
        var bytes = [UInt8](repeating: 0, count: expected.count + 1)
        var used = 0
        while used < bytes.count {
            let n = bytes.withUnsafeMutableBytes { b in
                read(fd, b.baseAddress!.advanced(by: used), b.count - used)
            }
            if n < 0 {
                let error = errno
                if error == EINTR { continue }
                return Reading(.readError, error)
            }
            if n == 0 { break }
            used += n
        }
        return Reading(expected.elementsEqual(bytes.prefix(used)) ? .exact : .mismatch)
    }
    let result = check()
    return close(fd) == 0 ? result : Reading(.closeError, errno)
}

struct Stamp: Codable {
    // Milliseconds relative to preparation. Only continuous time controls the deadline.
    let elapsed, awake, wall: Int64
    let state: Int
    let available: Bool
    func matches(_ locked: Bool) -> Bool {
        state == (locked ? 2 : 0) && available == !locked
    }
}

struct Observation: Codable {
    let file: Fixture
    let generation, alias: Int
    let requested, url, manager: Policy
    let start, beforeOpen, afterOpen, end: Stamp
    let result: Reading
    func stable(_ locked: Bool) -> Bool {
        [start, beforeOpen, afterOpen, end].allSatisfy { $0.matches(locked) }
    }
    var metadataOK: Bool {
        alias > 0 && url == manager &&
        (requested == .systemDefault ? [.a, .c, .unprotected].contains(url) : url == requested)
    }
}

enum Kind: String, Codable {
    case prepare, created, replaced, ready, arm, deniedBudget, tick
    case resign, background, foreground, active, willLose, didGain
    case attempt, locked, stopped, expired, deadline, returned, verify, post
    case writeError, interrupted
}
struct Event: Codable {
    let kind: Kind
    let start: Stamp
    let files: [Observation]
    let end: Stamp
}

struct Experiment: Codable {
    var schema = 2
    var events = [Event]()
    var prepared: Bool {
        guard events.count >= 15, events.first?.kind == .prepare else { return false }
        var current = Set<Int>()
        for (i, file) in Fixture.allCases.enumerated() {
            let pair = events[(1+2*i)...(2+2*i)]
            for (j, event) in pair.enumerated() {
                guard event.kind == (j == 0 ? .created : .replaced),
                      event.start.matches(false), event.end.matches(false),
                      event.files.count == 1, let r = event.files.first,
                      r.file == file, r.generation == j+1, r.requested == file.requested(j+1),
                      r.stable(false), r.metadataOK, r.result.access == .exact else { return false }
            }
            let new = events[2+2*i].files[0].alias
            guard (new != events[1+2*i].files[0].alias) == file.atomic,
                  current.insert(new).inserted else { return false }
        }
        return true
    }
    func encode() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

struct Window {
    let origin: Int64
    var background = false
    static let limit: Int64 = 45_000
    enum Decision { case wait, sample, deadline, returned }
    func decide(_ stamp: Stamp, _ event: Kind) -> Decision {
        if stamp.elapsed - origin >= Self.limit { return .deadline }
        if background && (event == .foreground || event == .didGain || stamp.state == 0) { return .returned }
        return background && stamp.matches(true) ? .sample : .wait
    }
}

#if os(iOS)
struct ShareReport: Transferable {
    let bytes: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { (report: ShareReport) in report.bytes }
            .suggestedFileName("ProtectionLab-v2.json")
    }
}

@MainActor
final class Trial: NSObject, ObservableObject {
    enum Phase { case idle, preparing, ready, running, stopped, done }
    @Published private(set) var state = Phase.idle
    @Published private(set) var status = "Prepare one isolated trial while unlocked."
    @Published private(set) var report: ShareReport?
    private var experiment = Experiment()
    private var aliases = [UInt64: Int]()
    private var start = ContinuousClock.now
    private var wake = SuspendingClock.now
    private var wall = Date()
    private var window: Window?
    private var token: UIBackgroundTaskIdentifier = .invalid
    private var timer: Timer?
    private let parent = URL.applicationSupportDirectory.appendingPathComponent("Relock", isDirectory: true)
    private var directory: URL?
    private let fm = FileManager.default
    private let signals: [Notification.Name: Kind] = [
        UIApplication.willResignActiveNotification: .resign,
        UIApplication.didEnterBackgroundNotification: .background,
        UIApplication.willEnterForegroundNotification: .foreground,
        UIApplication.didBecomeActiveNotification: .active,
        UIApplication.protectedDataWillBecomeUnavailableNotification: .willLose,
        UIApplication.protectedDataDidBecomeAvailableNotification: .didGain
    ]
    private var available: Bool { UIApplication.shared.isProtectedDataAvailable }
    private var unlocked: Bool { available && UIApplication.shared.applicationState == .active }

    override init() {
        super.init()
        for name in signals.keys {
            NotificationCenter.default.addObserver(self, selector: #selector(signal(_:)), name: name, object: nil)
        }
        // Never resume a measurement or carry a file alias across a launch.
        if let last = (1...8).reversed().map({ folder($0) }).first(where: { fm.fileExists(atPath: $0.path) }) {
            state = .done
            status = "Prior trial found. No measurement resumed."
            do {
                var prior = try JSONDecoder().decode(Experiment.self, from: Data(contentsOf: last.appendingPathComponent("record.json")))
                guard prior.schema == 2, prior.events.count <= 128, let end = prior.events.last?.end else { throw Problem.invalid }
                if prior.events.last?.kind != .post {
                    // A zero-duration marker at the last checkpoint, never a new measurement.
                    prior.events.append(Event(kind: .interrupted, start: end, files: [], end: end))
                    status = "Interrupted. Share the last partial checkpoint. NOT VERIFIED."
                }
                report = ShareReport(bytes: try prior.encode())
            } catch { status = "Checkpoint unavailable. Stop and review. NOT VERIFIED." }
        }
    }
    private enum Problem: Error { case invalid }
    private func folder(_ n: Int) -> URL { parent.appendingPathComponent("trial-\(n)", isDirectory: true) }
    private func stamp() -> Stamp {
        func ms(_ duration: Duration) -> Int64 {
            let d = duration.components
            return d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000
        }
        return Stamp(elapsed: ms(start.duration(to: .now)), awake: ms(wake.duration(to: .now)),
                     wall: Int64(Date().timeIntervalSince(wall) * 1000),
                     state: UIApplication.shared.applicationState.rawValue, available: available)
    }
    private func observe(_ f: Fixture, _ generation: Int, _ file: URL) -> Observation {
        let first = stamp()
        var info = stat()
        let inode = lstat(file.path, &info) == 0 ? identity(info) : nil
        var alias = 0
        if let inode {
            alias = aliases[inode] ?? (aliases.count + 1)
            aliases[inode] = alias
        }
        let urlClass: Policy
        let managerClass: Policy
        do {
            var url = URL(fileURLWithPath: file.path)
            url.removeAllCachedResourceValues()
            if let type = try url.resourceValues(forKeys: [.fileProtectionKey]).fileProtection {
                switch type.rawValue {
                case "NSURLFileProtectionComplete": urlClass = .a
                case "NSURLFileProtectionCompleteUntilFirstUserAuthentication": urlClass = .c
                case "NSURLFileProtectionNone": urlClass = .unprotected
                default: urlClass = .other
                }
            } else { urlClass = .missing }
        } catch { urlClass = .error }
        do {
            if let type = try fm.attributesOfItem(atPath: file.path)[.protectionKey] as? FileProtectionType {
                switch type {
                case .complete: managerClass = .a
                case .completeUntilFirstUserAuthentication: managerClass = .c
                case .none: managerClass = .unprotected
                default: managerClass = .other
                }
            } else { managerClass = .missing }
        } catch { managerClass = .error }
        let path = file.path
        let expected = f.bytes(generation)
        let before = stamp()
        var after = before
        let result = freshRead(path, expected, inode) { after = stamp() }
        return Observation(file: f, generation: generation, alias: alias, requested: f.requested(generation),
                           url: urlClass, manager: managerClass, start: first, beforeOpen: before,
                           afterOpen: after, end: stamp(), result: result)
    }

    private func release() {
        timer?.invalidate()
        timer = nil
        window = nil
        let old = token
        token = .invalid
        if old != .invalid { UIApplication.shared.endBackgroundTask(old) }
    }
    @discardableResult
    private func record(_ kind: Kind, from time: Stamp? = nil, files: [Observation] = []) -> Bool {
        let event = Event(kind: kind, start: time ?? stamp(), files: files, end: stamp())
        experiment.events.append(event)
        do {
            guard let directory, experiment.events.count <= 128 else { throw Problem.invalid }
            let bytes = try experiment.encode()
            try bytes.write(to: directory.appendingPathComponent("record.json"),
                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            release()
            state = .done
            status = "Checkpoint failed. Stop. NOT VERIFIED."
            report = nil
            return false
        }
    }

    func prepare() {
        guard unlocked, state == .idle || state == .done else { return }
        do {
            var root = parent
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
            guard let dir = (1...8).map({ folder($0) }).first(where: { !fm.fileExists(atPath: $0.path) }),
                  mkdir(dir.path, 0o700) == 0 else { throw Problem.invalid }
            directory = dir
            state = .preparing
            report = nil
            aliases = [:]
            experiment = Experiment()
            start = .now
            wake = .now
            wall = Date()
            guard record(.prepare) else { return }
            for f in Fixture.allCases {
                let file = dir.appendingPathComponent(f.rawValue)
                for generation in 1...2 {
                    let time = stamp()
                    var options = f.requested(generation).options
                    if f.atomic { options.insert(.atomic) }
                    try f.bytes(generation).write(to: file, options: options)
                    let observed = observe(f, generation, file)
                    guard record(generation == 1 ? .created : .replaced, from: time, files: [observed]) else { return }
                }
            }
            guard experiment.prepared, record(.ready) else {
                if state == .preparing { finish("Preparation inconsistent. Stop. NOT VERIFIED.") }
                return
            }
            state = .ready
            status = "Seven controls ready. Arm, then lock immediately."
        } catch {
            if state == .preparing, record(.writeError) { finish("Write failed. Stop. NOT VERIFIED.") }
            else { status = "Preparation failed. Stop. NOT VERIFIED." }
        }
    }

    private func batch(_ kind: Kind) -> Bool {
        guard let directory else { return false }
        let time = stamp()
        let files = Fixture.allCases.map { observe($0, 2, directory.appendingPathComponent($0.rawValue)) }
        return record(kind, from: time, files: files)
    }

    func arm() {
        guard state == .ready, unlocked else { return }
        let first = stamp()
        token = UIApplication.shared.beginBackgroundTask(withName: "Finish synthetic access measurement") { [weak self] in
            self?.stop(.expired)
        }
        guard token != .invalid else {
            if record(.deniedBudget) { finish("No background budget. NOT VERIFIED.") }
            return
        }
        state = .running
        window = Window(origin: first.elapsed)
        guard record(.arm, from: first) else { return }
        status = "Lock now. Unlock once after about 25 seconds."
        timer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(tick(_:)), userInfo: nil, repeats: true)
    }

    @objc private func tick(_ source: Timer) { if source === timer { sample(.tick) } }
    @objc private func signal(_ note: Notification) {
        guard let kind = signals[note.name] else { return }
        if state == .running { sample(kind) }
        else if state == .stopped { record(kind) }
    }

    private func sample(_ kind: Kind) {
        guard state == .running, record(kind) else { return }
        if kind == .background { window?.background = true }
        guard let window else { return }
        switch window.decide(stamp(), kind) {
        case .wait: return
        case .returned: stop(.returned)
        case .deadline: stop(.deadline)
        case .sample:
            // Persist intent first. Only a complete bracketed batch can be reviewed.
            guard record(.attempt), stamp().matches(true) else {
                if state == .running { stop(.returned) }
                return
            }
            if batch(.locked) { stop(nil) }
        }
    }

    func stop(_ reason: Kind?) {
        guard state == .running else { return }
        if let reason, !record(reason) { return }
        state = .stopped
        release()
        status = "When unlocked, verify all seven files. No result until review."
    }
    func verify() {
        guard state == .stopped, unlocked, record(.verify), batch(.post) else { return }
        finish("Saved. Share the JSON for independent review. NOT VERIFIED until reviewed.")
    }
    private func finish(_ text: String) {
        state = .done
        status = text
        report = (try? experiment.encode()).map { ShareReport(bytes: $0) }
    }
}

@main
struct ProtectionLabApp: App {
    @StateObject private var trial = Trial()
    @State private var confirm = false
    var body: some Scene {
        WindowGroup {
            Form {
                Section("Disposable controls only") {
                    Text(trial.status)
                    if trial.state == .idle { Button("Prepare seven files") { trial.prepare() } }
                    if trial.state == .ready { Button("Arm one relock") { trial.arm() } }
                    if trial.state == .running { Button("Stop observation") { trial.stop(.stopped) } }
                    if trial.state == .stopped { Button("Verify after unlock") { trial.verify() } }
                    if let report = trial.report {
                        ShareLink(item: report, preview: SharePreview("Synthetic relock JSON")) {
                            Label("Share JSON", systemImage: "square.and.arrow.up")
                        }
                        Button("Separate trial…") { confirm = true }
                    }
                }
            }.confirmationDialog("Save the previous JSON first. It stays on disk, but only the latest is selectable.",
                                 isPresented: $confirm, titleVisibility: .visible) {
                Button("Prepare new files") { trial.prepare() }
            }
        }
    }
}
#endif
