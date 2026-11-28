import SwiftUI
import WidgetKit

struct Entry: TimelineEntry {
    let date: Date
    let snap: Snapshot?
    /// Judged once, when the file was read. Later entries reuse that read, so
    /// they carry its verdict rather than re-judging old timestamps against a
    /// later clock (which would warn while the helper is healthy).
    var stale = false
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: Date(), snap: nil) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        let snap = Snapshot.load()
        completion(Entry(date: Date(), snap: snap, stale: snap?.isStale(at: Date()) ?? false))
    }

    /// One entry now and one just after each upcoming :20/:50 window, so the
    /// "next" line moves on by itself. The helper reloads us when data changes.
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let now = Date()
        let snap = Snapshot.load()
        let stale = snap?.isStale(at: now) ?? false
        var entries = [Entry(date: now, snap: snap, stale: stale)]
        let horizon = now.addingTimeInterval(12 * 3600)
        for w in snap?.windows ?? [] {
            let d = Date(timeIntervalSince1970: TimeInterval(w + 1))
            if d > now && d < horizon { entries.append(Entry(date: d, snap: snap, stale: stale)) }
            if entries.count >= 13 { break }
        }
        // Ask again when the entries run out, or in an hour at most so a
        // missed helper reload or a stopped helper still shows up. Changes
        // in between come from the helper's reload.
        let end = min(entries.last!.date, now.addingTimeInterval(3600))
        completion(Timeline(entries: entries, policy: .after(max(end, now.addingTimeInterval(30 * 60)))))
    }
}

enum Fmt {
    static func clock(_ d: Date, relativeTo now: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "h:mm"
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return f.string(from: d) }
        if let t = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(d, inSameDayAs: t) {
            return f.string(from: d) + " tmrw"
        }
        f.dateFormat = "EEE h:mm"
        return f.string(from: d)
    }
}

struct Header: View {
    let entry: Entry
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("GTG").font(.headline.weight(.bold))
            if entry.stale {
                Image(systemName: "wifi.exclamationmark").font(.caption2).foregroundStyle(.orange)
            }
            Spacer()
            if let s = entry.snap {
                if let p = s.pause(at: entry.date) {
                    Text("paused till \(p)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if let n = s.nextWindow(after: entry.date) {
                    Text("next ~\(Fmt.clock(n, relativeTo: entry.date))")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct Strip: View {
    let cells: [Snapshot.Cell]
    var body: some View {
        HStack(spacing: 2) {
            ForEach(cells, id: \.hour) { c in
                VStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(c.mark == "#" ? Color.green : Color.primary.opacity(c.mark == "." ? 0.18 : 0.06))
                        .frame(height: 10)
                    Text(String(format: "%02d", c.hour)).font(.system(size: 7).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct WeekBars: View {
    let days: [Snapshot.Day]
    var height: CGFloat = 22
    var body: some View {
        let top = max(1, days.map(\.count).max() ?? 1)
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(days, id: \.date) { d in
                VStack(spacing: 1) {
                    if d.count > 0 { Text("\(d.count)").font(.system(size: 7).monospacedDigit()) }
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(d.count > 0 ? Color.green.opacity(0.8) : Color.primary.opacity(0.12))
                        .frame(width: 8, height: max(2, height * CGFloat(d.count) / CGFloat(top)))
                    Text(Self.initial(d.date)).font(.system(size: 7)).foregroundStyle(.secondary)
                }
            }
        }
    }
    static func initial(_ iso: String) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: iso) else { return "" }
        f.dateFormat = "EEEEE"
        return f.string(from: d)
    }
}

struct GTGView: View {
    @Environment(\.widgetFamily) var family
    let entry: Entry

    var body: some View {
        if let s = entry.snap {
            VStack(alignment: .leading, spacing: 6) {
                Header(entry: entry)
                if let pick = s.suggestion {
                    Text("suggested: \(pick)").font(.caption).lineLimit(1)
                }
                if family == .systemLarge {
                    VStack(alignment: .leading, spacing: 2) {
                        if s.today.sets.isEmpty {
                            Text("nothing yet today").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(Array(s.today.sets.suffix(7).enumerated()), id: \.offset) { _, r in
                            HStack(spacing: 8) {
                                Text(r.time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Text(r.text).font(.caption).lineLimit(1).strikethrough(r.skipped)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                } else if let last = s.today.sets.last(where: { !$0.skipped }) {
                    Text("last \(last.time)  \(last.text)").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Strip(cells: s.today.strip)
                HStack(alignment: .bottom) {
                    Text("\(s.today.tally.sets) sets · \(s.today.tally.hoursHit)/\(s.today.tally.hoursSoFar)h")
                        .font(.caption.monospacedDigit().weight(.semibold))
                    Spacer()
                    WeekBars(days: s.week, height: family == .systemLarge ? 40 : 18)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("GTG").font(.headline.weight(.bold))
                Text("no snapshot yet").font(.caption).foregroundStyle(.secondary)
                Text("run bin/gtg-widget-snapshot").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

struct GTGWidget: Widget {
    static let kind = "GTGWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: Provider()) { entry in
            GTGView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("GTG")
        .description("Today's sets, the week, and when the next nudge can come.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

@main
struct GTGWidgets: WidgetBundle {
    var body: some Widget { GTGWidget() }
}
