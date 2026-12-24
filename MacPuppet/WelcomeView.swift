import Network
import SwiftUI

/// First run: what the app needs on the Mac, pairing, local network access and
/// the Mac's address. Every step can be passed.
struct WelcomeView: View {
    @EnvironmentObject private var setup: Setup
    @EnvironmentObject private var video: VideoSession
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @AppStorage("connectMode") private var mode = "video"

    @StateObject private var nearby = NearbySearch()
    @State private var host = ""
    @State private var pasteFailed = false

    var body: some View {
        NavigationStack {
            Form {
                switch setup.step {
                case .welcome: welcome
                case .pair: pair
                case .network: network
                case .finish: finish
                }
            }
            .id(setup.step)  // each step starts at the top
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Reopened from the connect screen, it starts at pairing.
                if let previous = Setup.Step(rawValue: setup.step.rawValue - 1),
                   !(setup.reopened && previous == .welcome) {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Back", systemImage: "chevron.backward") { setup.step = previous }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(setup.reopened ? "Close" : "Skip Setup") { setup.finish() }
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // Back from Settings, or from the permission prompt.
            if phase == .active { nearby.restart() }
        }
        .onDisappear { nearby.stop() }
    }

    private func title(_ title: String, _ text: String) -> some View {
        Section {
            VStack(spacing: 12) {
                Image("PuppetDark")
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 88, height: 88)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(text)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
    }

    @ViewBuilder private var welcome: some View {
        title("Mac Puppet", "Control your Mac from this iPhone: see its screen, hear it, type and click.")
        Section {
            Label("Your Mac needs to be running Mac Puppet Helper, its menu bar app. The project's README explains how to install it.",
                  systemImage: "laptopcomputer")
        }
        Section {
            Button("Continue") { setup.step = .pair }
        }
    }

    @ViewBuilder private var pair: some View {
        title("Pair with Your Mac", "Pairing gives this iPhone the key that encrypts the connection.")
        Section {
            Text("On the Mac, open Mac Puppet Helper in the menu bar, choose Set Up & Pair iPhone, then Show Code. Scan the code with the iPhone's Camera app and tap the link.")
        }
        Section {
            HStack {
                Text("Or paste")
                Spacer()
                PasteButton(payloadType: String.self) { strings in
                    let text = strings.first ?? ""
                    Task { @MainActor in pasteFailed = !setup.paste(text) }
                }
                .buttonBorderShape(.capsule)
            }
            if pasteFailed {
                Text("That isn't a Mac Puppet pairing link or key.")
                    .font(.footnote).foregroundStyle(.red)
            }
        } footer: {
            Text("Choose Copy Link or Copy Key on the Mac first. Universal Clipboard brings it here.")
        }
        Section {
            if setup.isPaired {
                Label("Paired", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            Button(setup.isPaired ? "Continue" : "Skip for Now") { setup.step = .network }
        }
    }

    @ViewBuilder private var network: some View {
        title("Find Your Mac Nearby",
              "Local network access lets Mac Puppet reach your Mac over direct Wi-Fi, your hotspot or the same network. iOS asks you to allow it.")
        Section {
            switch nearby.state {
            case .idle:
                Button("Allow Local Network") { nearby.start() }
            case .looking:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Looking for your Mac…")
                }
            case .notFound:
                Label("No Mac found yet. Check that it's awake and nearby, with Wi-Fi on and Mac Puppet Helper running.",
                      systemImage: "questionmark.circle")
            case .found:
                Label("Found your Mac", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .denied:
                Label("Local Network is off for Mac Puppet.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        }
        Section {
            Button(nearby.state == .idle ? "Not Now" : "Continue") {
                setup.step = .finish
            }
        }
    }

    @ViewBuilder private var finish: some View {
        title(setup.isPaired ? "Ready to Connect" : "Almost There",
              setup.isPaired ? "Keep your Mac awake, with Mac Puppet Helper running."
                  : "This iPhone isn't paired yet. You can finish pairing from the connect screen.")
        Section {
            TextField("e.g. my-macbook or 100.x.y.z", text: $host)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
        } header: {
            Text("Mac Tailscale name or IP")
        } footer: {
            Text("Optional, for when you're away from the Mac. Install Tailscale on both devices and sign in to the same account.")
        }
        .onAppear { host = HostSettings.load().hostname }
        .onChange(of: setup.revision) { host = HostSettings.load().hostname }
        if setup.isPaired {
            Section {
                Button("Connect") { done(connect: true) }
            }
        }
        Section {
            Button("Done") { done(connect: false) }
        }
    }

    private func done(connect: Bool) {
        var settings = HostSettings.load()
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        if trimmed != settings.hostname {
            settings.hostname = trimmed
            settings.save()
        }
        nearby.stop()
        if connect {
            // With no address, the nearby route is the one that can work.
            video.connect(host: trimmed, trackpadOnly: mode == "remote",
                          route: trimmed.isEmpty && nearby.state == .found ? .direct : .automatic)
        }
        setup.finish()
    }
}

/// Browses for the helper, which is what makes iOS ask about the local network.
/// iOS has no way to ask whether it was allowed, only to see it refused.
@MainActor
private final class NearbySearch: ObservableObject {
    enum State { case idle, looking, notFound, found, denied }

    @Published private(set) var state = State.idle
    private var browser: NWBrowser?
    private var patience: Task<Void, Never>?

    func start() {
        stop()
        if state != .found { state = .looking }
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: VideoProtocol.directService, domain: nil), using: parameters)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                guard let self, browser === self.browser, !results.isEmpty else { return }
                self.state = .found
            }
        }
        browser.stateUpdateHandler = { [weak self] update in
            MainActor.assumeIsolated {
                guard let self, browser === self.browser else { return }
                switch update {
                case .waiting(let error), .failed(let error):
                    // kDNSServiceErr_PolicyDenied
                    if case .dns(let code) = error, code == -65570 { self.state = .denied }
                default:
                    break
                }
            }
        }
        browser.start(queue: .main)
        patience = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, self.state == .looking else { return }
            self.state = .notFound
        }
    }

    /// Only once the user has asked for a search.
    func restart() {
        if state != .idle { start() }
    }

    func stop() {
        patience?.cancel()
        browser?.cancel()
        browser = nil
    }
}
