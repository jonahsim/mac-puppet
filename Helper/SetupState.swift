import Foundation

/// Whether the setup window opens by itself. Someone who already has an access
/// key set the helper up before the window existed and never sees it unasked.
/// Someone new sees it on every launch until they finish it, since allowing
/// Screen Recording restarts the helper partway through.
///
/// Read this before `VideoServer` is created: that makes the key, after which a
/// new user looks like an existing one. Nothing here depends on the version.
struct SetupState {
    private static let stateKey = "setupState"
    private static let servicesKey = "setupStartedServices"
    /// The current key file and MacPocket Helper's.
    static let keyPaths = ["Mac Puppet Helper/key", "MacPocketHelper/key"]

    private let defaults: UserDefaults
    /// Setup isn't finished.
    private(set) var isPending: Bool

    init(defaults: UserDefaults = .standard,
         support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) {
        self.defaults = defaults
        switch defaults.string(forKey: Self.stateKey) {
        case "pending":
            isPending = true
        case "done":
            isPending = false
        default:
            isPending = !Self.keyPaths.contains {
                FileManager.default.fileExists(atPath: support.appendingPathComponent($0).path)
            }
            defaults.set(isPending ? "pending" : "done", forKey: Self.stateKey)
        }
    }

    /// The listeners were started during setup, so macOS has already asked
    /// about the network and Bluetooth and they can start at launch.
    var startedServices: Bool {
        get { defaults.bool(forKey: Self.servicesKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.servicesKey) }
    }

    mutating func finish() {
        isPending = false
        defaults.set("done", forKey: Self.stateKey)
    }
}
