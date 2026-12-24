import SwiftUI

struct ConnectView: View {
    @EnvironmentObject private var session: VNCSession
    @EnvironmentObject private var video: VideoSession
    @EnvironmentObject private var setup: Setup
    /// "video" or "remote" (Trackpad). Low Data, once "standard", is now Rescue Mode.
    @AppStorage("connectMode") private var mode = "video"

    @State private var settings = HostSettings.load()
    @State private var needsPairing = false
    @StateObject private var wake = MacWake()
    @StateObject private var hotspot = HotspotSender()
    @AppStorage("hotspotName") private var hotspotName = ""
    @State private var hotspotPassword = PasswordStore.load(account: "hotspot-password") ?? ""
    /// Launching with MACPUPPET_CONNECT set to video or trackpad connects at once,
    /// so the Mac can bring a session back after installing an update.
    private static var launchMode = ProcessInfo.processInfo.environment["MACPUPPET_CONNECT"]

    private var puppetLogo: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Image("PuppetDark")
                .renderingMode(.original)
                .resizable()
                .scaledToFit()
                .frame(width: 40, height: 40)
                .scaleEffect(1.2) // Enlarge the artwork without changing the toolbar layout.
                .accessibilityLabel("Mac Puppet")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if needsPairing {
                    Section {
                        Button("Set Up…") { setup.reopen() }
                            .disabled(wake.running)
                    } footer: {
                        Text("This iPhone isn't paired with a Mac yet.")
                    }
                }

                Section {
                    Picker("Mode", selection: $mode) {
                        Text("Video").tag("video")
                        Text("Trackpad").tag("remote")
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    TextField("e.g. my-macbook or 100.x.y.z", text: $settings.hostname)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: {
                    Text("Mac Tailscale name or IP")
                } footer: {
                    Text("Needed when away from the Mac.")
                }

                Section {
                    TextField("Hotspot name", text: $hotspotName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Hotspot password", text: $hotspotPassword)
                    Button(action: sendHotspot) {
                        HStack {
                            Text("Send Hotspot to Mac")
                            Spacer()
                            if hotspot.isSending { ProgressView() }
                        }
                    }
                    .disabled(hotspotName.isEmpty || hotspot.isSending || wake.running)
                    switch hotspot.state {
                    case .sending(let step):
                        Text(step).font(.footnote).foregroundStyle(.secondary)
                    case .joined:
                        Text("The Mac joined your hotspot. Connecting…").font(.footnote).foregroundStyle(.secondary)
                    case .failed(let message):
                        Text(message).font(.footnote).foregroundStyle(.red)
                    case .idle:
                        EmptyView()
                    }
                } header: {
                    Text("Start Mac-Hotspot connection")
                } footer: {
                    Text("Uses your custom “\(HotspotSender.resetShortcut)” iPhone Shortcut, otherwise manually toggle Hotspot in Settings first.")
                }

                Section {
                    if wake.running {
                        HStack {
                            ProgressView()
                            Text("Waiting for Mac…")
                            Spacer()
                            Button("Cancel") { wake.cancel() }
                        }
                        Text(wake.background ? "Checking for up to 30 minutes. You can leave the app." :
                             "Keep Mac Puppet open. The screen will stay on for up to 30 minutes.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Button("Wake up Mac", systemImage: "sunrise") {
                            settings.save()
                            wake.start(host: settings.hostname)
                        }
                        .disabled(hotspot.isSending)
                        if let message = wake.message {
                            Text(message).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    if !wake.running {
                        Text("May take up to 30 minutes.")
                    }
                }

                Section {
                    Button("Connect") { connect() }
                }

                Section {
                    NavigationLink {
                        ShareSettings()
                    } label: {
                        Label("File Sharing", systemImage: "folder")
                    }
                }

                if !wake.running, case .failed(let message) = video.phase {
                    Section("Connection failed") {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.red)
                        if video.offerDirect {
                            Button("Use local offline connection") { connect(route: .direct) }
                        }
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if #available(iOS 26.0, *) {
                    puppetLogo.sharedBackgroundVisibility(.hidden)
                } else {
                    puppetLogo
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        RescueView(settings: $settings)
                    } label: {
                        Label("Rescue Mode", systemImage: "lifepreserver")
                    }
                    .disabled(wake.running)
                }
            }
            .onChange(of: setup.revision) {
                settings = HostSettings.load()
                needsPairing = setup.needsPairing
            }
            .onAppear {
                needsPairing = setup.needsPairing
                if mode != "remote" { mode = "video" }
                if let wanted = Self.launchMode {
                    Self.launchMode = nil
                    wake.cancel()
                    session.disconnect()
                    video.connect(host: settings.hostname, trackpadOnly: wanted == "trackpad", retryFor: 30)
                }
            }
            .onOpenURL { url in
                if url.host == "hotspot-reset" { hotspot.shortcutFinished(url) }
            }
            .onChange(of: hotspot.state) { _, state in
                guard case .joined(let address) = state else { return }
                session.disconnect()
                if let address {
                    // Straight across the hotspot: Tailscale would detour through its relay.
                    video.connect(host: settings.hostname, trackpadOnly: mode == "remote",
                                  route: .hotspot(address), retryFor: 30)
                } else {
                    // No address given: let Connect find the Mac. Tailscale takes a little
                    // while to come up on the new network.
                    video.connect(host: settings.hostname, trackpadOnly: mode == "remote", retryFor: 60)
                }
            }
        }
    }

    private func sendHotspot() {
        PasswordStore.save(hotspotPassword, account: "hotspot-password")
        hotspot.send(name: hotspotName.trimmingCharacters(in: .whitespaces), password: hotspotPassword,
                     key: PasswordStore.load(account: "video-key"))
    }

    private func connect(route: VideoSession.Route = .automatic) {
        wake.cancel()
        settings.save()
        session.disconnect()
        video.connect(host: settings.hostname, trackpadOnly: mode == "remote", route: route)
    }
}

/// macOS Screen Sharing (VNC), for when Mac Puppet Helper can't be reached.
struct RescueView: View {
    @EnvironmentObject private var session: VNCSession
    @Binding var settings: HostSettings
    @State private var password = PasswordStore.load() ?? ""
    @State private var portText = ""

    var body: some View {
        Form {
            Section {
                Text("Uses the Mac's own Screen Sharing instead of Mac Puppet Helper. It sends single frames rather than video, so it's slower and has no sound, but it works when Mac Puppet Helper is not running or you're logged out of the Mac.")
                    .font(.callout)
                Label("Not encrypted over Wi-Fi: others on the network could see the screen and what you type. Use the Mac's Tailscale name or IP.",
                      systemImage: "lock.open")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            Section {
                TextField("Host (e.g. my-macbook or 100.x.y.z)", text: $settings.hostname)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("Port", text: $portText)
                    .keyboardType(.numberPad)
            } header: {
                Text("Mac")
            } footer: {
                Text("The Mac's Tailscale name or IP, or its local name or IP on the same Wi-Fi.")
            }

            Section {
                TextField("Mac account name", text: $settings.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)
                SecureField("Password", text: $password)
                    .textContentType(.password)
                Toggle("Remember password", isOn: $settings.savePassword)
            } header: {
                Text("Login")
            } footer: {
                Text("The same account name and password you use to log in on the Mac. Screen Sharing must be on in System Settings › General › Sharing.")
            }

            Section {
                Button(action: connect) {
                    HStack {
                        Text(session.phase == .connecting ? "Connecting…" : "Connect")
                        Spacer()
                        if session.phase == .connecting { ProgressView() }
                    }
                }
                .disabled(settings.hostname.isEmpty || session.phase == .connecting)

                if session.phase == .connecting {
                    Button("Cancel", role: .destructive) { session.disconnect() }
                }
            }

            if case .failed(let message) = session.phase {
                Section("Connection failed") {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Rescue Mode")
        .onAppear { portText = String(settings.port) }
    }

    private func connect() {
        settings.port = UInt16(portText) ?? 5900
        settings.save()
        if settings.savePassword {
            PasswordStore.save(password)
        } else {
            PasswordStore.delete()
        }
        session.connect(to: settings, password: password)
    }
}
