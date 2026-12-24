import AppKit
import CoreBluetooth
import ScreenCaptureKit
import ServiceManagement
import SwiftUI

/// The setup and pairing window: live status of what the helper needs, and the
/// pairing code. It asks macOS for nothing until a button is pressed.
final class SetupWindow: NSObject, NSWindowDelegate {
    /// Argument for a second copy of the helper that only reports Screen
    /// Recording, which a running process keeps answering as it did at first.
    static let screenCheckArgument = "--check-screen-recording"

    private let model = SetupModel()
    private var window: NSWindow?
    private var timer: Timer?
    private var checkingScreen = false
    /// Starts the listeners, if they aren't running.
    private let startListening: () -> Void
    private let server: () -> VideoServer?
    private let isListening: () -> Bool
    private let toggleLoginItem: () -> Void
    private let finish: () -> Void
    private let isPending: () -> Bool

    init(server: @escaping () -> VideoServer?, isListening: @escaping () -> Bool,
         startListening: @escaping () -> Void, toggleLoginItem: @escaping () -> Void,
         isPending: @escaping () -> Bool, finish: @escaping () -> Void) {
        self.server = server
        self.isListening = isListening
        self.startListening = startListening
        self.toggleLoginItem = toggleLoginItem
        self.isPending = isPending
        self.finish = finish
        super.init()
        model.perform = { [weak self] in self?.perform($0) }
    }

    func show() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 680),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = "Mac Puppet Setup"
            window.isReleasedWhenClosed = false
            let content = NSHostingController(rootView: SetupView(model: model))
            content.sizingOptions = [.minSize]
            window.contentViewController = content
            window.setContentSize(NSSize(width: 560, height: min(680, (NSScreen.main?.visibleFrame.height ?? 720) - 40)))
            window.delegate = self
            window.center()
            self.window = window
            model.showingCode = false
            model.status.phoneConnected = false
        }
        refresh()
        if timer == nil {
            let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in self?.refresh() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        // A menu bar app has no Dock icon or menus; a window needs both, to be
        // found again after a trip to System Settings and to take ⌘W and ⌘Q.
        Self.installMainMenu()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func phoneConnected() {
        model.status.phoneConnected = true
        model.showingCode = false
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        window = nil
        model.showingCode = false
        NSApp.setActivationPolicy(.accessory)
        // It has been explained by now, and without this no phone can connect.
        startListening()
    }

    private static func installMainMenu() {
        guard NSApp.mainMenu == nil else { return }
        let main = NSMenu()
        func submenu(_ title: String, _ items: [(String, Selector, String)]) {
            let menu = NSMenu(title: title)
            for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        submenu("Mac Puppet Helper", [("Quit Mac Puppet Helper", #selector(NSApplication.terminate(_:)), "q")])
        submenu("Edit", [("Copy", #selector(NSText.copy(_:)), "c"),
                         ("Select All", #selector(NSText.selectAll(_:)), "a")])
        submenu("Window", [("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
                           ("Close", #selector(NSWindow.performClose(_:)), "w")])
        NSApp.mainMenu = main
    }

    // MARK: Status

    private func refresh() {
        var status = model.status
        if CGPreflightScreenCaptureAccess() {
            status.screenRecording = .allowed
        } else if status.screenRecording != .needsRelaunch {
            checkScreenRecording()
        }
        status.accessibility = AXIsProcessTrusted() || CGPreflightPostEventAccess()
        status.listening = isListening()
        status.bluetooth = switch CBManager.authorization {
        case .allowedAlways: .allowed
        case .notDetermined: .notAsked
        default: .denied
        }
        status.loginItem = switch SMAppService.mainApp.status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        default: .off
        }
        status.installed = Bundle.main.bundlePath.contains("/Applications/")
        status.tailscaleInstalled = Self.tailscaleInstalled
        status.tailscaleAddress = VideoServer.tailscaleAddress()
        status.screenSharing = Self.screenSharingIsOn
        status.sleepGuard = FileManager.default.fileExists(
            atPath: "/Library/LaunchDaemons/dev.personal.macpocket.sleep.plist")
        status.sleepGuardCommand = Self.sleepGuardCommand
        status.key = server()?.key
        if server()?.hasPhone == true { status.phoneConnected = true }
        model.status = status
    }

    private func checkScreenRecording() {
        guard !checkingScreen, let executable = Bundle.main.executableURL else { return }
        let process = Process()
        process.executableURL = executable
        process.arguments = [Self.screenCheckArgument]
        process.terminationHandler = { [weak self] process in
            let allowed = process.terminationStatus == 0
            DispatchQueue.main.async {
                self?.checkingScreen = false
                if allowed { self?.model.status.screenRecording = .needsRelaunch }
            }
        }
        checkingScreen = (try? process.run()) != nil
    }

    private static var tailscaleInstalled: Bool {
        ["io.tailscale.ipn.macsys", "io.tailscale.ipn.macos"].contains {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        } || ["/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"].contains {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    /// Whether anything on this Mac answers on the VNC port.
    private static var screenSharingIsOn: Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(5900).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    /// With the full path when the source this was built from is still there.
    private static let sleepGuardCommand: String = {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("SleepGuard/install.sh").path
        guard FileManager.default.fileExists(atPath: script) else { return "sudo ./SleepGuard/install.sh" }
        return "sudo '\(script.replacingOccurrences(of: "'", with: "'\\''"))'"
    }()

    // MARK: Actions

    private func perform(_ action: SetupAction) {
        switch action {
        case .allowScreenRecording:
            model.status.screenRequested = true
            CGRequestScreenCaptureAccess()
            // Recent macOS may not list the app for the call above alone. This
            // only asks what could be captured.
            Task.detached { _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        case .openScreenRecording:
            openSettings("com.apple.preference.security?Privacy_ScreenCapture")
        case .allowAccessibility:
            model.status.accessibilityRequested = true
            // macOS may show no dialog, so open the pane if it isn't allowed.
            if !CGRequestPostEventAccess() { openSettings("com.apple.preference.security?Privacy_Accessibility") }
        case .openAccessibility:
            openSettings("com.apple.preference.security?Privacy_Accessibility")
        case .askForAudio:
            model.status.audioRequested = true
            if #available(macOS 14.2, *) { AudioTapTest.run() }
        case .startListening:
            startListening()
        case .openBluetooth:
            openSettings("com.apple.preference.security?Privacy_Bluetooth")
        case .getTailscale:
            NSWorkspace.shared.open(URL(string: "https://tailscale.com/download")!)
        case .openSharing:
            openSettings("com.apple.Sharing-Settings.extension")
        case .toggleLoginItem:
            toggleLoginItem()
        case .approveLoginItem:
            SMAppService.openSystemSettingsLoginItems()
        case .showCode:
            startListening()
            model.showingCode = true
        case .hideCode:
            model.showingCode = false
        case .copyLink:
            if let link = model.link { copy(link.url.absoluteString, secret: true) }
        case .copyKey:
            if let key = model.status.key { copy(key, secret: true) }
        case .copyCommand:
            copy(model.status.sleepGuardCommand, secret: false)
        case .relaunch:
            relaunch()
            return
        case .done:
            if isPending() { finish() }
            window?.close()
            return
        }
        refresh()
    }

    private func openSettings(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:\(pane)")!)
    }

    private func copy(_ text: String, secret: Bool) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
        // Clipboard managers skip what is marked this way.
        if secret { board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) }
    }

    /// Without asking for a new instance, macOS only activates this one.
    private func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            DispatchQueue.main.async {
                if let error { log("Could not relaunch: \(error.localizedDescription)") } else { NSApp.terminate(nil) }
            }
        }
    }
}
