import CoreImage.CIFilterBuiltins
import SwiftUI

/// What the setup window shows. `SetupWindow` keeps it current.
struct SetupStatus {
    enum ScreenRecording { case notAllowed, needsRelaunch, allowed }
    enum Bluetooth { case notAsked, allowed, denied }
    enum LoginItem { case off, on, needsApproval }

    var screenRecording = ScreenRecording.notAllowed
    var screenRequested = false
    var accessibility = false
    var accessibilityRequested = false
    var audioRequested = false
    var listening = false
    var bluetooth = Bluetooth.notAsked
    var loginItem = LoginItem.off
    var installed = true
    var tailscaleInstalled = false
    var tailscaleAddress: String?
    var screenSharing = false
    var sleepGuard = false
    var sleepGuardCommand = "sudo ./SleepGuard/install.sh"
    var phoneConnected = false
    /// The access key, once the server has one.
    var key: String?
}

enum SetupAction {
    case allowScreenRecording, openScreenRecording, allowAccessibility, openAccessibility
    case askForAudio, startListening, openBluetooth
    case getTailscale, openSharing, toggleLoginItem, approveLoginItem
    case showCode, hideCode, copyLink, copyKey, copyCommand
    case relaunch, done
}

@Observable final class SetupModel {
    var status = SetupStatus()
    /// The pairing code stays hidden until asked for.
    var showingCode = false
    @ObservationIgnored var perform: (SetupAction) -> Void = { _ in }

    var link: PairingLink? {
        status.key.flatMap { PairingLink(key: $0, host: status.tailscaleAddress) }
    }
}

struct SetupView: View {
    let model: SetupModel
    private var status: SetupStatus { model.status }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Set Up Mac Puppet").font(.title2.bold())
                Text("Allow access on this Mac, then pair your iPhone.").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 20)
            Form {
                permissions
                phone
                optional
            }
            .formStyle(.grouped)
            Divider()
            footer
        }
        .frame(minWidth: 520, minHeight: 420)
    }

    // MARK: Permissions

    private var permissions: some View {
        Section("Permissions") {
            screenRecording
            SetupRow(title: "Accessibility", done: status.accessibility, detail: accessibilityDetail) {
                if !status.accessibility {
                    if status.accessibilityRequested {
                        button("Open Settings", .openAccessibility)
                    } else {
                        button("Allow…", .allowAccessibility)
                    }
                }
            }
            SetupRow(title: "Mac’s Sound", done: nil,
                     detail: "To play it on your iPhone in Video. If you don’t ask now, macOS asks the first time you turn sound on.") {
                if status.audioRequested {
                    Text("Asked").foregroundStyle(.secondary)
                } else {
                    button("Ask Now", .askForAudio)
                }
            }
            SetupRow(title: "Network and Bluetooth",
                     done: status.listening && status.bluetooth == .allowed,
                     detail: networkDetail) {
                if !status.listening {
                    button("Allow…", .startListening)
                } else if status.bluetooth == .denied {
                    button("Open Settings", .openBluetooth)
                }
            }
        }
    }

    private var screenRecording: some View {
        let detail = switch status.screenRecording {
        case .allowed: "To show this screen on your iPhone."
        case .needsRelaunch: "Allowed. Relaunch to apply it."
        case .notAllowed: status.screenRequested
            ? "Turn on Mac Puppet Helper in Screen & System Audio Recording, then relaunch."
            : "To show this screen on your iPhone."
        }
        return SetupRow(title: "Screen & System Audio Recording",
                        done: status.screenRecording == .allowed, detail: detail) {
            if status.screenRecording == .notAllowed {
                if status.screenRequested {
                    button("Open Settings", .openScreenRecording)
                } else {
                    button("Allow…", .allowScreenRecording)
                }
            }
        }
    }

    private var accessibilityDetail: String {
        let purpose = "To move the pointer and type."
        guard !status.accessibility, #available(macOS 27.3, *) else { return purpose }
        return purpose + " The settings pane is called System & App Protection Override. If Mac Puppet Helper isn’t listed, add it with +, choosing Override System Protections if asked."
    }

    private var networkDetail: String {
        switch status.bluetooth {
        case .denied where status.listening:
            "Bluetooth isn’t allowed, so your iPhone can’t send this Mac its hotspot."
        default:
            "macOS asks for the local network, to reach your iPhone nearby, and Bluetooth, so it can send this Mac its hotspot."
        }
    }

    // MARK: iPhone

    private var phone: some View {
        Section("iPhone") {
            SetupRow(title: "Tailscale (optional)", done: status.tailscaleAddress != nil, detail: tailscaleDetail) {
                if !status.tailscaleInstalled && status.tailscaleAddress == nil {
                    button("Get Tailscale", .getTailscale)
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                SetupRow(title: "Pair Your iPhone", done: status.phoneConnected,
                         detail: status.phoneConnected ? "Your iPhone has connected."
                            : "First install Mac Puppet on the iPhone by building it with Xcode (see the README). Then scan the code with the Camera app.") {
                    if model.showingCode {
                        button("Hide", .hideCode)
                    } else {
                        button("Show Code", .showCode)
                    }
                }
                if model.showingCode { code }
            }
        }
    }

    private var tailscaleDetail: String {
        if let address = status.tailscaleAddress { return "Connected as \(address)." }
        if status.tailscaleInstalled { return "Installed, but not connected. Sign in to connect from anywhere." }
        return "To connect from anywhere, use it on this Mac and your iPhone with the same account."
    }

    @ViewBuilder private var code: some View {
        if let link = model.link, let image = Self.qrCode(link.url.absoluteString) {
            VStack(spacing: 10) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: 180, height: 180)
                    .padding(12)
                    .background(.white, in: RoundedRectangle(cornerRadius: 8))
                Text("Anyone with this code or the key can control your Mac. Keep it private.")
                    .font(.callout)
                Text(link.host == nil
                     ? "Without Tailscale the code holds only the key."
                     : "The code holds the key and this Mac’s Tailscale address.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    button("Copy Link", .copyLink)
                    button("Copy Key", .copyKey)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
        } else {
            Text("No access key. See ~/Library/Logs/Mac Puppet Helper.log.").foregroundStyle(.secondary)
        }
    }

    private static func qrCode(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        // Enlarged here so that drawing it can't blur the squares.
        guard let output = filter.outputImage?.samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: 12, y: 12)) else { return nil }
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(output, from: output.extent)
    }

    // MARK: Optional

    private var optional: some View {
        Section("Optional") {
            SetupRow(title: "Open at Login", done: status.loginItem == .on, detail: loginDetail) {
                if status.loginItem == .needsApproval {
                    button("Open Settings", .approveLoginItem)
                } else {
                    button(status.loginItem == .on ? "Turn Off" : "Turn On", .toggleLoginItem)
                }
            }
            SetupRow(title: "Screen Sharing", done: status.screenSharing,
                     detail: "For Rescue Mode, when the helper isn’t running or you’re logged out. Leave “VNC viewers may control screen with password” off.") {
                if !status.screenSharing { button("Open Settings", .openSharing) }
            }
            VStack(alignment: .leading, spacing: 8) {
                SetupRow(title: "Keep Awake (SleepGuard)", done: status.sleepGuard,
                         detail: status.sleepGuard
                            ? "Installed. Choose a mode in the menu bar."
                            : "Keeps the Mac awake for your iPhone, even with the lid shut. To install, run this in Terminal from the source folder.") {}
                if !status.sleepGuard {
                    HStack(alignment: .firstTextBaseline) {
                        Text(status.sleepGuardCommand)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        button("Copy", .copyCommand)
                    }
                    .padding(.leading, 26)
                }
            }
        }
    }

    private var loginDetail: String {
        if status.loginItem == .needsApproval { return "Approve it under Login Items." }
        if !status.installed {
            return "Move Mac Puppet Helper to your Applications folder first, so this and its permissions stay with it."
        }
        return "So your iPhone can connect after a restart."
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Text("Reopen this from the menu bar to pair another iPhone.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            if status.screenRecording == .needsRelaunch {
                button("Relaunch", .relaunch).keyboardShortcut(.defaultAction)
            } else {
                // Preflight can't be trusted to notice a new grant, so offer it anyway.
                if status.screenRequested && status.screenRecording == .notAllowed {
                    button("Relaunch", .relaunch)
                }
                button("Done", .done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func button(_ title: String, _ action: SetupAction) -> some View {
        Button(title) { model.perform(action) }
    }
}

private struct SetupRow<Trailing: View>: View {
    let title: String
    /// Nil where macOS gives no way to tell.
    let done: Bool?
    let detail: String
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done == true ? "checkmark.circle.fill" : done == nil ? "circle.dotted" : "circle")
                .foregroundStyle(done == true ? AnyShapeStyle(.green) : AnyShapeStyle(.tertiary))
                .frame(width: 16)
                .accessibilityLabel(done == true ? "Done" : done == nil ? "Status unknown" : "Not done")
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}
