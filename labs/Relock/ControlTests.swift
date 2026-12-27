import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Synthetic contract tests. The example JSON never leaves temporary test storage.
@main
struct ControlTests {
    static func main() throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let file = dir.appendingPathComponent("control")
        let body = Fixture.cAtomic.bytes(2)
        try body.write(to: file)
        var info = stat()
        precondition(lstat(file.path, &info) == 0)
        let known = identity(info)!
        var samples = 0
        func access(_ path: URL) -> Reading {
            freshRead(path.path, body, known) { samples += 1 }
        }
        precondition(access(file).access == .exact)
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let symlink = access(link)
        precondition(symlink.access == .openError && !symlink.denied)
        let missing = access(dir.appendingPathComponent("missing"))
        precondition(!missing.denied && missing.code == ENOENT)
        try (body + Data([0])).write(to: file)
        precondition(access(file).access == .mismatch)
        try Data(body.dropLast()).write(to: file)
        precondition(access(file).access == .mismatch)
        try body.write(to: file, options: .atomic)
        precondition(access(file).access == .identityError && samples == 6)
        for kind in [Access.readError, .identityError, .closeError, .mismatch] {
            precondition(!Reading(kind, EACCES).denied)
        }
        precondition(Reading(.openError, EACCES).denied && Reading(.openError, EPERM).denied)
        precondition(!Reading(.openError, EIO).denied)
        print("PASS fresh descriptors, symlink, missing, extra, short, replacement and errno distinctions")

        func stamp(_ n: Int64, _ state: Int = 0, _ available: Bool = true) -> Stamp {
            Stamp(elapsed: n, awake: n, wall: n, state: state, available: available)
        }
        var clock = Window(origin: 100)
        precondition(clock.decide(stamp(200), .willLose) == .wait)
        precondition(clock.decide(stamp(300, 2, false), .tick) == .wait)
        clock.background = true
        precondition(clock.decide(stamp(400, 2), .willLose) == .wait)
        precondition(clock.decide(stamp(500, 2, false), .tick) == .sample)
        precondition(clock.decide(stamp(500, 2), .didGain) == .returned)
        let late = Stamp(elapsed: 45100, awake: 501, wall: 501, state: 2, available: false)
        precondition(clock.decide(late, .tick) == .deadline)
        print("PASS notification-only, foreground, unavailable, return, sleep-inclusive deadline")

        var experiment = Experiment()
        func add(_ k: Kind, _ t: Stamp, _ files: [Observation] = []) {
            experiment.events.append(Event(kind: k, start: t, files: files, end: t))
        }
        func observe(_ f: Fixture, _ g: Int, _ time: Stamp) -> Observation {
            let old = 1 + Fixture.allCases.firstIndex(of: f)! * 2
            let expected = f.requested(g)
            let policy = expected == .systemDefault ? Policy.c : expected
            let result = !time.available && policy == .a ? Reading(.openError, 13) : Reading(.exact)
            return Observation(file: f, generation: g, alias: old + (f.atomic && g == 2 ? 1 : 0),
                               requested: expected, url: policy, manager: policy, start: time,
                               beforeOpen: time, afterOpen: time, end: time, result: result)
        }
        add(.prepare, stamp(0))
        for file in Fixture.allCases {
            for g in 1...2 {
                let t = stamp(Int64(experiment.events.count))
                add(g == 1 ? .created : .replaced, t, [observe(file, g, t)])
            }
        }
        precondition(experiment.prepared)
        add(.ready, stamp(20))
        add(.arm, stamp(100))
        add(.resign, stamp(300, 1))
        add(.willLose, stamp(500, 1))
        add(.background, stamp(600, 2))
        for i in 1...10 { add(.tick, stamp(Int64(i * 1000), 2)) }
        let locked = stamp(11000, 2, false)
        add(.tick, locked)
        add(.attempt, locked)
        add(.locked, locked, Fixture.allCases.map { observe($0, 2, locked) })
        add(.didGain, stamp(25000, 2))
        add(.foreground, stamp(25010, 1))
        add(.active, stamp(25100))
        add(.verify, stamp(26700))
        add(.post, stamp(26701), Fixture.allCases.map { observe($0, 2, stamp(26701)) })
        experiment.schema = 2002 // explicit test-only marker, never accepted as a field report
        let encoded = try experiment.encode()
        let decoded = try JSONDecoder().decode(Experiment.self, from: encoded)
        let twice = try decoded.encode()
        precondition(decoded.prepared && encoded == twice)
        try encoded.write(to: dir.appendingPathComponent("artificial.json"))
        print("PASS Swift Codable round-trip, seven controls and generation relationships (synthetic)")
    }
}
