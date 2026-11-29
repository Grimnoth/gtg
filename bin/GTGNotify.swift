// GTGNotify -- a Notification Center banner with Log / Snooze / Other buttons.
//
// Why this exists: osascript's `display notification` is posted under a bundle
// that has no notification permission, so macOS drops it silently. A real
// (ad-hoc signed) app bundle with its own bundle id gets its own permission,
// and a notification, unlike the modal `display alert`, never steals focus and
// never interrupts a recording.
//
//   GTGNotify --title T --message M [--timeout SECS]
//   GTGNotify --check            exit 0 if notifications are allowed, else 2
//
// stdout is ONE line, the same words the modal prints, so gtg-nudge's answer
// handling is shared:  "Did it" | "Snooze" | "Other..." | "__TIMEOUT__"
// Clicking the banner body or swiping it away is Snooze: a stray click must
// never log a set. SIGTERM removes the banner and answers Snooze, which is how
// gtg-nudge takes it down when the set was logged somewhere else.
// Exit 2: notifications are not allowed (nothing was shown); 1: error.
//
// Diagnostics go to stderr, including Focus: a Focus mode (Mindfulness, Do
// Not Disturb, ...) silences banners even when posting succeeds. The helper
// still posts and waits, but it says so, rather than timing out silently.

import AppKit
import UserNotifications

func arg(_ name: String) -> String? {
  let a = CommandLine.arguments
  guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
  return a[i + 1]
}

func say(_ s: String) { FileHandle.standardOutput.write(Data((s + "\n").utf8)) }
func warn(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

func authName(_ v: UNAuthorizationStatus) -> String {
  switch v {
  case .notDetermined: return "notDetermined"
  case .denied:        return "denied"
  case .authorized:    return "authorized"
  case .provisional:   return "provisional"
  case .ephemeral:     return "ephemeral"
  @unknown default:    return "\(v.rawValue)"
  }
}

func settingName(_ v: UNNotificationSetting) -> String {
  switch v {
  case .notSupported: return "notSupported"
  case .disabled:     return "disabled"
  case .enabled:      return "enabled"
  @unknown default:   return "\(v.rawValue)"
  }
}

func styleName(_ v: UNAlertStyle) -> String {
  switch v {
  case .none:   return "none"
  case .banner: return "banner"
  case .alert:  return "alert"
  @unknown default: return "\(v.rawValue)"
  }
}

func describe(_ s: UNNotificationSettings) -> String {
  "status=\(authName(s.authorizationStatus)) alertSetting=\(settingName(s.alertSetting)) alertStyle=\(styleName(s.alertStyle)) lockScreen=\(settingName(s.lockScreenSetting)) notificationCenter=\(settingName(s.notificationCenterSetting)) timeSensitive=\(settingName(s.timeSensitiveSetting))"
}

// Unofficial, but needs no extra permission: a non-empty storeAssertionRecords
// list is the current Focus mode. Empty or unreadable means "not on" / unknown.
func activeFocusModes() -> [String] {
  let p = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/DoNotDisturb/DB/Assertions.json")
  guard let data = try? Data(contentsOf: p),
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let root = (obj["data"] as? [[String: Any]])?.first,
        let recs = root["storeAssertionRecords"] as? [[String: Any]] else { return [] }
  var seen = Set<String>()
  var names: [String] = []
  for r in recs {
    guard let d = r["assertionDetails"] as? [String: Any],
          let id = d["assertionDetailsModeIdentifier"] as? String,
          seen.insert(id).inserted else { continue }
    names.append(
      id.replacingOccurrences(of: "com.apple.focus.", with: "")
        .replacingOccurrences(of: "com.apple.donotdisturb.mode.", with: "")
        .replacingOccurrences(of: "com.apple.sleep.", with: "")
    )
  }
  return names
}

func warnIfFocused() {
  let modes = activeFocusModes()
  let listed = modes.isEmpty ? "none in Assertions.json" : modes.joined(separator: ", ")
  // Allow lists are per mode. usernoted may be using a different mode than
  // Assertions.json (measured 2026-11-29: Personal silenced a test while
  // Assertions still listed Mindfulness). Point at Control Center.
  warn("Focus assertions: \(listed). If the banner only appears in Notification Center, add GTGNotify under the mode Control Center shows (System Settings > Focus > Allowed Notifications > Apps). Allow lists are per mode.")
}

let center = UNUserNotificationCenter.current()
// One id per run. A banner left behind by a run that died is answered by the
// app macOS relaunches for the click, never by a later run's helper.
let id = "gtg-nudge-" + UUID().uuidString
var finished = false

// Always on the main queue, once. Removal is asynchronous, so exit waits for a
// round trip to Notification Center behind it, with a short cap.
func finish(_ answer: String, code: Int32 = 0) {
  DispatchQueue.main.async {
    guard !finished else { return }
    finished = true
    center.removeDeliveredNotifications(withIdentifiers: [id])
    center.removePendingNotificationRequests(withIdentifiers: [id])
    if !answer.isEmpty { say(answer) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(code) }
    center.getDeliveredNotifications { _ in exit(code) }
  }
}

final class Delegate: NSObject, UNUserNotificationCenterDelegate {
  func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                              withCompletionHandler done: @escaping () -> Void) {
    done()
    guard r.notification.request.identifier == id else { return }
    switch r.actionIdentifier {
    case "did":   finish("Did it")
    case "other": finish("Other...")
    default:      finish("Snooze")   // snooze, body click, dismiss
    }
  }
  // Still show it if this process counts as the foreground app. Without these
  // options macOS swallows a banner from the delivering app itself.
  func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                              withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
    done([.banner, .list, .sound])
  }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = Delegate()
center.delegate = delegate

let checkOnly = CommandLine.arguments.contains("--check")
// No --message means macOS relaunched this app for a click on a stale banner.
// Post nothing: a ghost nudge would be worse than a missed click.
if !checkOnly && arg("--message") == nil { exit(1) }
let title = arg("--title") ?? "GTG"
let message = arg("--message") ?? "Time for a set."
let timeout = Double(arg("--timeout") ?? "") ?? 300

var signals: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
  signal(sig, SIG_IGN)
  let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
  src.setEventHandler { finish("Snooze") }
  src.resume()
  signals.append(src)
}

center.requestAuthorization(options: [.alert, .sound]) { granted, err in
  if let err = err { warn("authorization error: \(err.localizedDescription)") }
  center.getNotificationSettings { s in
    warnIfFocused()
    warn("settings: \(describe(s)) granted=\(granted) bundle=\(Bundle.main.bundleIdentifier ?? "nil")")
    guard granted, s.authorizationStatus == .authorized || s.authorizationStatus == .provisional,
          s.alertSetting != .disabled, s.alertStyle != .none else {
      warn("notifications not allowed for GTGNotify (status \(s.authorizationStatus.rawValue)); System Settings > Notifications > GTGNotify")
      exit(2)
    }
    if checkOnly { exit(0) }
    let actions = [
      UNNotificationAction(identifier: "did", title: "Log it", options: []),
      UNNotificationAction(identifier: "snooze", title: "Snooze", options: []),
      UNNotificationAction(identifier: "other", title: "Other...", options: []),
    ]
    center.setNotificationCategories([
      UNNotificationCategory(identifier: "gtg", actions: actions, intentIdentifiers: [],
                             options: [.customDismissAction])
    ])
    let c = UNMutableNotificationContent()
    c.title = title
    c.body = message
    c.categoryIdentifier = "gtg"
    c.sound = .default
    // .timeSensitive is reduced to Default: usernoted logs "missing
    // authorization", and the entitlement cannot be ad-hoc signed (the
    // process is killed). .active is the real level we can use.
    c.interruptionLevel = .active
    warn("posting interruptionLevel=active")
    center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil)) { err in
      if let err = err {
        warn("could not post: \(err.localizedDescription)")
        // UNErrorCodeNotificationsNotAllowed: nothing was shown, so say so.
        exit((err as NSError).domain == UNErrorDomain && (err as NSError).code == 1 ? 2 : 1)
      }
      warn("posted id=\(id) (add() returned no error)")
      // A stop that arrived while this was in flight: take it back down.
      DispatchQueue.main.async {
        if finished {
          center.removeDeliveredNotifications(withIdentifiers: [id])
          return
        }
        // Confirm it actually landed in Notification Center, not just accepted.
        center.getDeliveredNotifications { notes in
          let here = notes.contains { $0.request.identifier == id }
          warn(here
            ? "in Notification Center history: yes (the system accepted it; this does not prove a banner was shown)"
            : "in Notification Center history: no (not listed yet, or already dismissed)")
        }
      }
    }
  }
}

DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish("__TIMEOUT__") }
app.run()
