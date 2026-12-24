import Foundation
import Network

/// What the phone itself is connected to, as iOS reports it. Wi-Fi with no
/// working internet (a plane or hotel login page) still counts as Wi-Fi.
enum PhoneNetwork {
    private static let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
    private static let cellular = NWPathMonitor(requiredInterfaceType: .cellular)

    /// Call at launch, so the answers are ready by the first connection.
    static func start() {
        wifi.start(queue: .main)
        cellular.start(queue: .main)
    }

    static var onWiFi: Bool { wifi.currentPath.status == .satisfied }
    static var hasNetwork: Bool { onWiFi || cellular.currentPath.status == .satisfied }

    /// Whether Wi-Fi is connected but can't reach the internet. Loads Apple's
    /// test page without cellular, which iOS would otherwise fall back to.
    static func wifiLacksInternet() async -> Bool {
        guard onWiFi else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsCellularAccess = false
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let page = URL(string: "https://captive.apple.com/hotspot-detect.html")!
        guard let (data, _) = try? await session.data(from: page) else { return true }
        return !String(decoding: data, as: UTF8.self).contains("<TITLE>Success</TITLE>")
    }
}
