import Foundation

/// The file bin/gtg-widget-snapshot writes. Read-only here: the widget is
/// sandboxed, holds no token and makes no network calls.
///
/// Every field decodes leniently. A missing or null field costs that field,
/// never the whole widget.
struct Snapshot: Decodable {
    struct SetRow: Decodable, Hashable {
        let time: String; let text: String; let skipped: Bool
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: JKey.self)
            time = c.str("time"); text = c.str("text"); skipped = c.bool("skipped")
        }
    }
    struct Cell: Decodable, Hashable {
        let hour: Int; let mark: String
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: JKey.self)
            hour = c.int("hour"); mark = c.str("mark")
        }
    }
    struct Tally: Decodable {
        var sets = 0, hoursHit = 0, hoursSoFar = 0
        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: JKey.self)
            sets = c.int("sets"); hoursHit = c.int("hours_hit"); hoursSoFar = c.int("hours_so_far")
        }
    }
    struct Today: Decodable {
        var sets: [SetRow] = [], strip: [Cell] = [], tally = Tally()
        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: JKey.self)
            sets = c.list("sets"); strip = c.list("strip")
            tally = (try? c.decodeIfPresent(Tally.self, forKey: JKey("tally"))) ?? Tally()
        }
    }
    struct Day: Decodable, Hashable {
        let date: String; let count: Int
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: JKey.self)
            date = c.str("date"); count = c.int("count")
        }
    }
    struct Plan: Decodable {
        let text: String
        init(from d: Decoder) throws { text = try d.container(keyedBy: JKey.self).str("text") }
    }

    let version: Int
    let generatedAt: Int
    let hubOK: Bool
    let dataAt: Int?
    let today: Today
    let week: [Day]
    let pick: String?
    let paused: String?
    let planNext: Plan?
    let windows: [Int]
    let pausedUntil: Int?

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: JKey.self)
        version = c.int("version")
        generatedAt = c.int("generated_at")
        hubOK = c.bool("hub_ok")
        dataAt = try? c.decodeIfPresent(Int.self, forKey: JKey("data_at"))
        today = (try? c.decodeIfPresent(Today.self, forKey: JKey("today"))) ?? Today()
        week = c.list("week")
        pick = try? c.decodeIfPresent(String.self, forKey: JKey("pick"))
        paused = try? c.decodeIfPresent(String.self, forKey: JKey("paused"))
        planNext = try? c.decodeIfPresent(Plan.self, forKey: JKey("plan_next"))
        windows = (try? c.decodeIfPresent([Int].self, forKey: JKey("windows"))) ?? []
        let rules = try? c.nestedContainer(keyedBy: JKey.self, forKey: JKey("rules"))
        pausedUntil = rules.flatMap { (try? $0.decodeIfPresent(Int.self, forKey: JKey("paused_until"))) ?? nil }
    }

    /// The hub's pause text, only while the pause still holds at `date`.
    func pause(at date: Date) -> String? {
        guard let p = paused else { return nil }
        if let until = pausedUntil, TimeInterval(until) <= date.timeIntervalSince1970 { return nil }
        return p
    }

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
        if let plan = planNext, !plan.text.isEmpty { return plan.text }
        return pick
    }

    /// Stale when the helper has stopped writing, or the hub has been failing,
    /// for twenty minutes. Judged at render time, not by the helper.
    func isStale(at date: Date) -> Bool {
        let now = date.timeIntervalSince1970
        if now - TimeInterval(generatedAt) > 20 * 60 { return true }
        return now - TimeInterval(dataAt ?? 0) > 20 * 60
    }
}

struct JKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue s: String) { stringValue = s }
    init?(intValue: Int) { nil }
}

extension KeyedDecodingContainer where Key == JKey {
    func str(_ k: String) -> String { ((try? decodeIfPresent(String.self, forKey: JKey(k))) ?? nil) ?? "" }
    func int(_ k: String) -> Int { ((try? decodeIfPresent(Int.self, forKey: JKey(k))) ?? nil) ?? 0 }
    func bool(_ k: String) -> Bool { ((try? decodeIfPresent(Bool.self, forKey: JKey(k))) ?? nil) ?? false }
    func list<T: Decodable>(_ k: String) -> [T] {
        // Element by element, so one bad row does not empty the list.
        guard var u = try? nestedUnkeyedContainer(forKey: JKey(k)) else { return [] }
        var out: [T] = []
        while !u.isAtEnd {
            if let v = try? u.decode(T.self) { out.append(v) } else { _ = try? u.decode(Skip.self) }
        }
        return out
    }
}

private struct Skip: Decodable { init(from d: Decoder) throws {} }
