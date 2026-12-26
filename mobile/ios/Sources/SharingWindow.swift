import Foundation

// 进度只计入 Nexus 真正应答的检查。失联、挂起或连续收到多个回复都不会补记。
struct SharingWindow {
    static let interval = 10
    static let minuteRange = 1...999_999
    static let presets = [15, 30, 60, 120]
    static let preference = "AgentDock.iOS.BackgroundMinutes"

    static func parseMinutes(_ value: String) -> Int? {
        let input = value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !input.isEmpty, input.utf8.count <= 6,
              input.utf8.allSatisfy({ (48...57).contains($0) }),
              let minutes = Int(input), minuteRange.contains(minutes) else { return nil }
        return minutes
    }
    let start: ContinuousClock.Instant
    let end: ContinuousClock.Instant
    let total: Int64
    private(set) var confirmed: Int64 = 0
    private var lastSlot: Int64 = -1
    private(set) var lastReply: ContinuousClock.Instant?

    init(minutes: Int, now: ContinuousClock.Instant) {
        precondition(Self.minuteRange.contains(minutes))
        start = now
        end = now.advanced(by:.seconds(minutes * 60))
        total = Int64(minutes * 60 / Self.interval)
    }

    func remaining(at now: ContinuousClock.Instant) -> Int {
        guard now < end else { return 0 }
        let parts = now.duration(to:end).components
        return Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0)
    }

    @discardableResult
    mutating func confirm(at now: ContinuousClock.Instant) -> Bool {
        guard now >= start, now < end else { return false }
        let slot = start.duration(to:now).components.seconds / Int64(Self.interval)
        guard slot > lastSlot else { return false }
        lastSlot = slot
        lastReply = now
        confirmed += 1
        return true
    }
}
