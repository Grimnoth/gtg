import Foundation

/// The file bin/gtg-widget-snapshot writes. Read-only here: the widget is
/// sandboxed, holds no token and makes no network calls.
struct Snapshot: Decodable {
    struct SetRow: Decodable, Hashable { let time: String; let text: String; let skipped: Bool }
    struct Cell: Decodable, Hashable { let hour: Int; let mark: String }
    struct Tally: Decodable { let sets: Int; let hours_hit: Int; let hours_so_far: Int }
    struct Today: Decodable { let date: String?; let sets: [SetRow]; let strip: [Cell]; let tally: Tally }
    struct Day: Decodable, Hashable { let date: String; let count: Int }
    struct Plan: Decodable { let hour: Int; let text: String; let why: String }

    let version: Int
    let generated_at: Int
    let hub_ok: Bool
    let data_at: Int?
    let today: Today
    let week: [Day]
    let pick: String?
    let paused: String?
    let plan_next: Plan?
    let windows: [Int]

    /// The real home, not the sandbox container NSHomeDirectory() reports.
    static var url: URL {
        let home = getpwuid(getuid()).flatMap { String(validatingUTF8: $0.pointee.pw_dir) }
            ?? NSHomeDirectory()
        return URL(fileURLWithPath: home).appendingPathComponent(".local/state/gtg/widget/snapshot.json")
    }

    static func load() -> Snapshot? {
        guard let data = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: data),
              snap.version == 1 else { return nil }
        return snap
    }

    /// First candidate fire at or after `date`.
    func nextWindow(after date: Date) -> Date? {
        let t = Int(date.timeIntervalSince1970)
        return windows.first { $0 >= t }.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    /// The suggestion: today's planned round when there is one, else the rotation's pick.
    var suggestion: String? {
        if let plan = plan_next, !plan.text.isEmpty { return plan.text }
        return pick
    }

    /// Only stale when the hub has been failing for a while; a quiet day is not stale.
    func isStale(at date: Date) -> Bool {
        guard !hub_ok else { return false }
        let last = TimeInterval(data_at ?? 0)
        return date.timeIntervalSince1970 - last > 20 * 60
    }
}
