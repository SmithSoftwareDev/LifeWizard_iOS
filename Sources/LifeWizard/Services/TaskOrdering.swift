import Foundation

enum TaskOrdering {
    static func titleThenID(_ lhs: LifeTask, _ rhs: LifeTask) -> Bool {
        let comparison = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
        if comparison != .orderedSame { return comparison == .orderedAscending }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}
