import AppKit
import NocaDiveCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options: DiveLaunchOptions
    private var controller: DiveController?

    init(options: DiveLaunchOptions) {
        self.options = options
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = DiveController(options: options)
        self.controller = controller
        controller.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()
    }
}

let opts = DiveLaunchOptions.parse(arguments: CommandLine.arguments)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate(options: opts)
app.delegate = delegate
app.run()
