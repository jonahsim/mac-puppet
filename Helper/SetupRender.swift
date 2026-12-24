import AppKit
import SwiftUI

/// `--render-setup <folder>`, for developers: writes pictures of the setup
/// window in made-up states, then exits. Nothing is served, asked for or read
/// from this Mac.
enum SetupRender {
    static let argument = "--render-setup"

    static func run(into folder: URL) {
        var new = SetupStatus()
        new.installed = true

        var midway = new
        midway.screenRequested = true
        midway.screenRecording = .needsRelaunch
        midway.accessibility = true
        midway.audioRequested = true
        midway.listening = true
        midway.bluetooth = .allowed
        midway.tailscaleInstalled = true
        midway.tailscaleAddress = "100.101.102.103"
        midway.key = "00112233445566778899aabbccddeeff"

        var done = midway
        done.screenRecording = .allowed
        done.loginItem = .on
        done.screenSharing = true
        done.sleepGuard = true
        done.phoneConnected = true

        var pairing = done
        pairing.phoneConnected = false

        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (name, status, code) in [("new", new, false), ("midway", midway, false),
                                         ("pairing", pairing, true), ("done", done, false)] {
                for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    let model = SetupModel()
                    model.status = status
                    model.showingCode = code
                    try render(SetupView(model: model), height: code ? 1180 : 900, appearance: appearance,
                               to: folder.appendingPathComponent("setup-\(name)-\(suffix).png"))
                }
            }
        } catch {
            print("Could not render: \(error)")
            exit(1)
        }
    }

    private static func render(_ view: SetupView, height: CGFloat, appearance: NSAppearance.Name,
                               to file: URL) throws {
        let frame = NSRect(x: 0, y: 0, width: 560, height: height)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        host.frame = frame
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])?.write(to: file)
    }
}
