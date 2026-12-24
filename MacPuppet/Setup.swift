import Foundation
import Security

/// Whether to show the welcome flow, and pairing links waiting to be confirmed.
@MainActor
final class Setup: ObservableObject {
    enum Step: Int { case welcome, pair, network, finish }

    /// A pairing link the user hasn't accepted yet, and what it would change.
    struct Offer: Identifiable {
        let id = UUID()
        let link: PairingLink
        let newKey: Bool
        /// A different key is saved now.
        let replacing: Bool
        /// The saved address, when the link names a different one.
        let otherHost: String?
        let changesNothing: Bool
    }

    @Published private(set) var showingWelcome = false
    /// The welcome flow was opened from the connect screen, not at first launch.
    @Published private(set) var reopened = false
    @Published var step = Step.welcome
    @Published var offer: Offer?
    /// Bumped when pairing saves, so screens reload what they read.
    @Published private(set) var revision = 0

    /// A plain flag, deliberately not tied to an app or schema version: setup is
    /// shown once. False means it was started and not finished.
    private static let doneKey = "welcomeDone"

    init() {
        evaluate()
    }

    var isPaired: Bool { PasswordStore.status(account: "video-key") == errSecSuccess }
    /// False also when the Keychain can't be read, as with the phone locked.
    var needsPairing: Bool { PasswordStore.status(account: "video-key") == errSecItemNotFound }

    /// Decides whether this is a new install. Safe to call again: a launch that
    /// can't read the Keychain records nothing and is decided later.
    func evaluate() {
        let defaults = UserDefaults.standard
        let environment = ProcessInfo.processInfo.environment
        // Launched from the Mac, which only happens to a phone being set up there.
        if ["MACPUPPET_VIDEO_KEY", "MACPOCKET_VIDEO_KEY", "MACPUPPET_CONNECT"].contains(where: { environment[$0] != nil }) {
            return finish()
        }
        if let done = defaults.object(forKey: Self.doneKey) as? Bool {
            showingWelcome = !done || reopened
            return
        }
        // Installs from before the welcome flow have no flag, only what they saved.
        let secrets = ["video-key", "mac-password", "hotspot-password"].map { PasswordStore.status(account: $0) }
        if defaults.object(forKey: "hostSettings") != nil || defaults.object(forKey: "connectMode") != nil
            || secrets.contains(errSecSuccess) {
            finish()
        } else if secrets.allSatisfy({ $0 == errSecItemNotFound }) {
            defaults.set(false, forKey: Self.doneKey)
            showingWelcome = true
        }
    }

    func reopen() {
        step = .pair
        reopened = true
        showingWelcome = true
    }

    func finish() {
        UserDefaults.standard.set(true, forKey: Self.doneKey)
        reopened = false
        showingWelcome = false
    }

    // MARK: Pairing

    /// A link from outside the app: always asks first.
    func open(_ url: URL) {
        guard let link = PairingLink(url: url) else { return }
        offer = makeOffer(link)
    }

    /// Text the user chose to paste, a link or a bare key. Asks first only if it
    /// would replace something. False if it is neither.
    func paste(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let link = URL(string: text).flatMap(PairingLink.init(url:)) ?? PairingLink(key: text) else {
            return false
        }
        let offer = makeOffer(link)
        if offer.replacing || offer.otherHost != nil {
            self.offer = offer
        } else {
            accept(offer, useLinkHost: true)
        }
        return true
    }

    private func makeOffer(_ link: PairingLink) -> Offer {
        let key = PasswordStore.load(account: "video-key")
        let host = HostSettings.load().hostname.trimmingCharacters(in: .whitespaces)
        let differs = link.host.map { !host.isEmpty && $0.caseInsensitiveCompare(host) != .orderedSame } ?? false
        let fills = link.host != nil && host.isEmpty
        return Offer(link: link, newKey: key != link.key, replacing: key != nil && key != link.key,
                     otherHost: differs ? host : nil,
                     changesNothing: key == link.key && !differs && !fills)
    }

    /// `useLinkHost` false keeps an address that is already saved.
    func accept(_ offer: Offer, useLinkHost: Bool) {
        if offer.newKey { PasswordStore.save(offer.link.key, account: "video-key") }
        if let host = offer.link.host {
            var settings = HostSettings.load()
            if useLinkHost || settings.hostname.trimmingCharacters(in: .whitespaces).isEmpty {
                settings.hostname = host
                settings.save()
            }
        }
        revision += 1
    }
}
