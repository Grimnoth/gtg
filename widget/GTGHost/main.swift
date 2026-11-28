import AppKit
import WidgetKit

// The host app exists so macOS has something to register the widget from.
// `GTG --reload-widgets` is what bin/gtg-widget-snapshot runs after the
// snapshot changes; it asks WidgetKit to redraw and exits.
let kind = "GTGWidget"

if CommandLine.arguments.contains("--reload-widgets") {
    WidgetCenter.shared.reloadTimelines(ofKind: kind)
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    exit(0)
}

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    func applicationDidFinishLaunching(_ note: Notification) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 120),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "GTG"
        let label = NSTextField(wrappingLabelWithString:
            "The GTG widget is installed.\n\nRight-click the desktop → Edit Widgets… → search \"GTG\" and drag it next to the clock.")
        label.frame = NSRect(x: 20, y: 16, width: 340, height: 90)
        w.contentView?.addSubview(label)
        w.center()
        w.makeKeyAndOrderFront(nil)
        window = w
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
