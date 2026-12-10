import Foundation

struct ForegroundSlice: Equatable {
    let start: Date
    let seconds: TimeInterval
    let beginsDay: Bool
}

enum ForegroundTimeline {
    // Caller passes observed monotonic duration. Never infer time after a crash.
    static func split(start: Date, elapsed: TimeInterval) -> [ForegroundSlice] {
        guard elapsed.isFinite, elapsed > 0 else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Taipei")!
        var cursor = start, remaining = elapsed
        var slices: [ForegroundSlice] = []
        while remaining > 0 {
            let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: cursor))!
            let seconds = min(30, min(remaining, midnight.timeIntervalSince(cursor)))
            slices.append(.init(start: cursor, seconds: seconds, beginsDay: cursor == calendar.startOfDay(for: cursor)))
            cursor = cursor.addingTimeInterval(seconds); remaining -= seconds
        }
        return slices
    }
}
