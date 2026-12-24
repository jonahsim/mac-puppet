import AppKit
import ServiceManagement

/// Menu bar app, so it is visible while it is able to share the screen.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var server: VideoServer?
    private var hotspot: HotspotJoiner?
    private var listening = false
    /// Read before the server is created, which makes the key.
    private var setup = SetupState()
    private lazy var setupWindow = SetupWindow(
        server: { [weak self] in self?.server },
        isListening: { [weak self] in self?.listening ?? false },
        startListening: { [weak self] in self?.startListening() },
        toggleLoginItem: { [weak self] in self?.toggleOpenAtLogin() },
        isPending: { [weak self] in self?.setup.isPending ?? false },
        finish: { [weak self] in self?.setup.finish() })
    private let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleOpenAtLogin),
                                       keyEquivalent: "")
    private let keepAwake = KeepAwakeMenu()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "iphone.radiowaves.left.and.right",
                                     accessibilityDescription: "Mac Puppet Helper")
        let menu = NSMenu()
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(keepAwake.item)
        FileBridge.shared.start()
        menu.addItem(FileBridge.shared.menuItem())
        menu.addItem(withTitle: "Set Up & Pair iPhone…", action: #selector(showSetup), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: "Quit Mac Puppet Helper",
                     action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item

        if CommandLine.arguments.contains("--enable-login-item") { setOpenAtLogin(true) }
        if CommandLine.arguments.contains("--test-audio-tap"), #available(macOS 14.2, *) { AudioTapTest.run() }
        showLoginItemState()

        // Someone new is asked by the setup window, once it has said why.
        if !setup.isPending {
            if !CGPreflightScreenCaptureAccess() {
                log("No Screen Recording permission. Allow it in System Settings, then relaunch.")
                CGRequestScreenCaptureAccess()
            }

            if !CGPreflightPostEventAccess() {
                log("No Accessibility permission. Allow it in System Settings, then relaunch.")
                CGRequestPostEventAccess()
            }
        }

        do {
            let server = try VideoServer()
            server.onPhoneConnected = { [weak self] in self?.phoneConnected() }
            self.server = server
        } catch {
            log("Could not start: \(error)")
        }
        // Listening makes macOS ask about the network and Bluetooth.
        if !setup.isPending || setup.startedServices { startListening() }
        if setup.isPending { setupWindow.show() }
    }

    private func startListening() {
        guard !listening, let server else { return }
        listening = true
        if setup.isPending { setup.startedServices = true }
        server.start()
        let hotspot = HotspotJoiner(key: server.key) { [weak server] in server?.hasPhone ?? false }
        hotspot.start()
        self.hotspot = hotspot
    }

    private func phoneConnected() {
        // Paired and able to watch and control: setup did its job.
        if setup.isPending && CGPreflightScreenCaptureAccess() && CGPreflightPostEventAccess() { setup.finish() }
        setupWindow.phoneConnected()
    }

    @objc private func showSetup() {
        setupWindow.show()
    }

    @objc private func toggleOpenAtLogin() {
        setOpenAtLogin(SMAppService.mainApp.status != .enabled)
        showLoginItemState()
    }

    private func setOpenAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            log("Could not change Open at Login: \(error.localizedDescription)")
        }
    }

    private func showLoginItemState() {
        let enabled = SMAppService.mainApp.status == .enabled
        loginItem.state = enabled ? .on : .off
        log("Open at Login: \(enabled ? "on" : "off")")
    }
}

// Answer and leave, before anything else is set up.
if CommandLine.arguments.contains(SetupWindow.screenCheckArgument) {
    exit(CGPreflightScreenCaptureAccess() ? 0 : 1)
}

let app = NSApplication.shared
if let flag = CommandLine.arguments.firstIndex(of: SetupRender.argument), flag + 1 < CommandLine.arguments.count {
    app.setActivationPolicy(.prohibited)
    SetupRender.run(into: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
    exit(0)
}
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
