import Foundation
import XCTest
@testable import LifeWizard

final class GraphAuditTests: XCTestCase {
    func task(_ n: Int) throws -> LifeTask {
        let id = UUID(uuidString: String(format:"03000000-0000-4000-8000-%012x",n))!
        return try LifeTask(id:id,draft:TaskDraft(id:id,title:"Synthetic \(n)"),createdAt:Date(timeIntervalSince1970:100))
    }
    func chain(_ count: Int, parent: Bool) throws -> [LifeTask] {
        var tasks = try (0..<count).map { try task($0+1) }
        if count > 1 {
            for i in 0..<(count-1) {
                if parent { tasks[i].parentTaskID = tasks[i+1].id }
                else { tasks[i].dependencyIDs = [tasks[i+1].id] }
            }
        }
        return tasks
    }

    func compare(_ tasks: [LifeTask]) {
        let original = FrozenTaskGraph(tasks:tasks), current = TaskGraph(tasks:tasks)
        let expected = original.integrityIssues(), actual = current.integrityIssues()
        XCTAssertEqual(actual,expected)
        XCTAssertEqual(actual.sorted { $0.sortKey < $1.sortKey }.first?.error,
                       expected.sorted { $0.sortKey < $1.sortKey }.first?.error)
        for task in tasks.prefix(12) {
            XCTAssertEqual(current.children(of:task.id),original.children(of:task.id))
            XCTAssertEqual(current.blockers(for:task),original.blockers(for:task))
            XCTAssertEqual(current.incomingReferences(to:task.id).children,original.incomingReferences(to:task.id).children)
            XCTAssertEqual(current.incomingReferences(to:task.id).dependents,original.incomingReferences(to:task.id).dependents)
            XCTAssertEqual(current.progress(for:task.id),original.progress(for:task.id))
            let a = current.descendants(of:task.id), b = original.descendants(of:task.id)
            XCTAssertEqual(a.map { $0.task },b.map { $0.task })
            XCTAssertEqual(a.map { $0.depth },b.map { $0.depth })
        }
    }

    func testCyclePredecessorsMissingReferencesAndLastDuplicateWinsMatchOracle() throws {
        for parents in [false,true] {
            var tasks = try chain(8,parent:parents)
            //1→...→6→4 cycle;7→8 is disconnected when cut at6.
            if parents { tasks[5].parentTaskID = tasks[3].id }
            else { tasks[5].dependencyIDs = [tasks[3].id, UUID()] }
            compare(tasks)
            let issues = TaskGraph(tasks:tasks).integrityIssues()
            for t in tasks.prefix(6) { XCTAssertTrue(issues.contains(parents ? .parentCycle(t.id) : .dependencyCycle(t.id))) }
            for t in tasks.suffix(2) { XCTAssertFalse(issues.contains(parents ? .parentCycle(t.id) : .dependencyCycle(t.id))) }
            var replacement = tasks[0]; replacement.parentTaskID = replacement.id; replacement.dependencyIDs = [replacement.id]
            compare(tasks + [replacement])
            compare([replacement] + tasks)
        }
    }

    func testSeededSharedPrerequisitesFanoutCorruptionAndDFSOrderMatchOracle() throws {
        var seed: UInt64 = 0x3000
        func next(_ bound:Int) -> Int { seed = seed &* 6364136223846793005 &+ 1; return Int((seed >> 32) % UInt64(bound)) }
        for count in 1...80 {
            var tasks = try (1...count).map { try task($0) }
            for i in tasks.indices {
                if next(4) != 0 { tasks[i].parentTaskID = tasks[next(count)].id }
                tasks[i].dependencyIDs = (0..<next(5)).map { _ in tasks[next(count)].id }
                if next(5) == 0 { tasks[i].dependencyIDs.append(try task(10_001).id) }
                if next(3) == 0 { tasks[i].status = .completed }
                if next(3) == 0 { tasks[i].priority = .urgent }
            }
            compare(tasks)
            compare(tasks.reversed())
        }
        compare([])
    }

    func testSelfCycleAndSharedDAGDoNotChangeEligibility() throws {
        var tasks = try (1...80).map { try task($0) }
        for i in 0..<79 { tasks[i].dependencyIDs = [tasks[79].id,tasks[79].id] }
        compare(tasks)
        let graph = TaskGraph(tasks:tasks), frozen = FrozenTaskGraph(tasks:tasks)
        for task in tasks { XCTAssertEqual(graph.hasUnresolvedDependencies(task),frozen.hasUnresolvedDependencies(task)) }
        XCTAssertTrue(graph.integrityIssues().isEmpty)
        tasks[79].dependencyIDs = [tasks[79].id]
        compare(tasks)
        XCTAssertEqual(TaskGraph(tasks:tasks).integrityIssues().count,80)
    }

    func testReproducibleGraphTimingAgainstFrozenOracle() throws {
        // Never run legacy recursive DFS at unsafe deep sizes. New10k proof is
        // separately gated until the iterative implementation has been installed.
        for parent in [false,true] {
            for count in [0,1,80,1_000,1_500,3_000] where parent || count <= 1_500 {
                let tasks = try chain(count,parent:parent)
                let graph = TaskGraph(tasks:tasks), old = FrozenTaskGraph(tasks:tasks)
                for sample in 0..<3 {
                    var start = ProcessInfo.processInfo.systemUptime
                    let expected = old.integrityIssues()
                    let oldSeconds = ProcessInfo.processInfo.systemUptime-start
                    start = ProcessInfo.processInfo.systemUptime
                    let actual = graph.integrityIssues()
                    let seconds = ProcessInfo.processInfo.systemUptime-start
                    XCTAssertEqual(actual,expected)
                    print("LW030_GRAPH parent=\(parent) n=\(count) sample=\(sample) old=\(oldSeconds) current=\(seconds)")
                }
            }
        }
    }

    func testTenThousandNodeTraversalAndCyclePredecessorsAreStackSafe() throws {
        for parent in [false,true] {
            var tasks = try chain(10_000,parent:parent)
            let start = ProcessInfo.processInfo.systemUptime
            let graph = TaskGraph(tasks:tasks)
            XCTAssertTrue(graph.integrityIssues().isEmpty)
            if parent {
                let descendants = graph.descendants(of:tasks.last!.id)
                XCTAssertEqual(descendants.count,9_999)
                XCTAssertEqual(descendants.last?.task.id,tasks.first?.id)
                XCTAssertEqual(descendants.last?.depth,9_999)
            }
            if parent { tasks[9_999].parentTaskID = tasks[9_990].id }
            else { tasks[9_999].dependencyIDs = [tasks[9_990].id] }
            XCTAssertEqual(TaskGraph(tasks:tasks).integrityIssues().count,10_000)
            print("LW030_DEEP parent=\(parent) n=10000 seconds=\(ProcessInfo.processInfo.systemUptime-start)")
        }
    }

    func testRecommendationAndExclusionPoliciesMatchFrozenProductionSelector() throws {
        let now = Date(timeIntervalSince1970:100)
        for variant in 0..<40 {
            var tasks = try (1...80).map { try task($0) }
            for i in tasks.indices {
                if i % 3 == 0, i > 0 { tasks[i].dependencyIDs = [tasks[i-1].id] }
                if i % 5 == 0, i > 0 { tasks[i].parentTaskID = tasks[i-1].id }
                if (i+variant) % 7 == 0 { tasks[i].status = .completed }
                if (i+variant) % 11 == 0 { tasks[i].status = .waiting }
                if i % 13 == 0 { tasks[i].organization = .later }
                if i % 17 == 0 { tasks[i].organization = .now }
                tasks[i].estimatedDurationMinutes = i % 20
                tasks[i].mentalEffort = .low; tasks[i].physicalEffort = .low
                if i % 4 == 0 { tasks[i].dueDate = now.addingTimeInterval(Double(i-variant)) }
            }
            let context = CapacityContext(availableMinutes:variant % 2 == 0 ? 10 : nil,focusedTaskID:tasks[variant].id)
            let excluded = Set(tasks.prefix(variant % 8).map(\.id))
            XCTAssertEqual(NextActionSelector().select(from:tasks,using:context,now:now,excluding:excluded),
                FrozenNextActionSelector().select(from:tasks,using:context,now:now,excluding:excluded))
        }
    }
}
