import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = EchoAppDelegate()
    app.delegate = delegate
    app.run()
}
