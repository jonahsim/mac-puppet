import SwiftUI

@main
struct MacPuppetApp: App {
    @StateObject private var session = VNCSession()
    @StateObject private var video = VideoSession()
    @StateObject private var setup = Setup()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        VideoSession.importKeyFromEnvironment()
        PhoneNetwork.start()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(session)
                .environmentObject(video)
                .environmentObject(setup)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                session.suspend()
                video.suspend()
            case .active:
                setup.evaluate()
                session.resumeIfNeeded()
                video.resumeIfNeeded()
            default: break
            }
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var session: VNCSession
    @EnvironmentObject private var video: VideoSession
    @EnvironmentObject private var setup: Setup

    var body: some View {
        screen
            // Here so a pairing link works whichever screen is up.
            .onOpenURL { setup.open($0) }
            .alert(offerTitle, isPresented: Binding(get: { setup.offer != nil },
                                                    set: { if !$0 { setup.offer = nil } }),
                   presenting: setup.offer, actions: offerActions, message: offerMessage)
    }

    @ViewBuilder private var screen: some View {
        if video.isActive {
            VideoScreen(video: video)
        } else if session.phase == .connected {
            RemoteScreen(session: session)
                .ignoresSafeArea()
                .statusBarHidden()
                .persistentSystemOverlays(.hidden)
        } else if setup.showingWelcome {
            WelcomeView()
        } else {
            ConnectView()
        }
    }

    private var offerTitle: String {
        guard let offer = setup.offer else { return "" }
        if offer.changesNothing { return "Already Paired" }
        if offer.replacing { return "Replace Access Key?" }
        return offer.newKey ? "Pair with This Mac?" : "Change the Mac's Address?"
    }

    @ViewBuilder private func offerActions(_ offer: Setup.Offer) -> some View {
        if offer.changesNothing {
            Button("OK") {}
        } else {
            if let other = offer.otherHost, let host = offer.link.host {
                Button("Use \(host)") { setup.accept(offer, useLinkHost: true) }
                if offer.newKey {
                    Button("Keep \(other)") { setup.accept(offer, useLinkHost: false) }
                }
            } else {
                Button(offer.replacing ? "Replace" : offer.newKey ? "Pair" : "Use Address",
                       role: offer.replacing ? .destructive : nil) {
                    setup.accept(offer, useLinkHost: true)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func offerMessage(_ offer: Setup.Offer) -> Text {
        if offer.changesNothing { return Text("This iPhone already has that key.") }
        var lines: [String] = []
        if offer.newKey { lines.append("Only continue if this code came from your own Mac.") }
        if offer.replacing { lines.append("It replaces the key this iPhone uses now.") }
        if let other = offer.otherHost, let host = offer.link.host {
            lines.append("The saved address is \(other). The code has \(host).")
        } else if let host = offer.link.host {
            lines.append("Mac address: \(host)")
        }
        return Text(lines.joined(separator: " "))
    }
}

struct RemoteScreen: UIViewControllerRepresentable {
    let session: VNCSession

    func makeUIViewController(context: Context) -> RemoteViewController {
        RemoteViewController(session: session)
    }

    func updateUIViewController(_ controller: RemoteViewController, context: Context) {}
}
