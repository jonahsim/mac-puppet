import Foundation

/// `macpuppet://pair?key=…&host=…`, which the helper shows as a QR code (and
/// text to copy) and the phone opens to learn the access key.
///
/// Anything on the phone can open such a link, so the app asks before it saves
/// one.
struct PairingLink: Equatable {
    /// 32 lowercase hex characters, as the helper stores it.
    let key: String
    /// The Mac's Tailscale address or name, when the helper knows it.
    let host: String?

    init?(key: String, host: String? = nil) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard key.count == 32, key.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        self.key = key
        let host = host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        self.host = !host.isEmpty && host.count <= 253 && host.unicodeScalars.allSatisfy(allowed.contains)
            ? host : nil
    }

    init?(url: URL) {
        guard url.scheme == "macpuppet", url.host == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let key = items.first(where: { $0.name == "key" })?.value else { return nil }
        self.init(key: key, host: items.first(where: { $0.name == "host" })?.value)
    }

    var url: URL {
        var components = URLComponents()
        components.scheme = "macpuppet"
        components.host = "pair"
        components.queryItems = [URLQueryItem(name: "key", value: key)]
        if let host { components.queryItems?.append(URLQueryItem(name: "host", value: host)) }
        return components.url!
    }
}
