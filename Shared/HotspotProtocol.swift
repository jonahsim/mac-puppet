import CoreBluetooth
import CryptoKit
import Foundation

/// Over Bluetooth, the phone asks the helper to join its Personal Hotspot, for
/// a Mac that is awake but has no network to be reached on.
///
/// The phone reads a fresh challenge, then writes the hotspot's name and
/// password sealed with the access key, with the challenge bound in. Only a
/// phone holding the key can send the Mac to a network, and a recorded
/// request can't be replayed. The helper answers the write once it has joined,
/// then gives its address on the hotspot.
enum HotspotProtocol {
    static let service = CBUUID(string: "60DEF77A-F2BF-4517-B684-F9E73AACA3A8")
    static let challenge = CBUUID(string: "86DD27D7-E9D9-4E8E-96A1-C6B00656A108")
    static let request = CBUUID(string: "F8E0E997-2225-4F35-BA54-438A02308BE9")
    /// The Mac's address on the hotspot, read after joining, so the phone can
    /// connect straight across it: Tailscale would detour through its relay.
    static let address = CBUUID(string: "0F3B7C52-5D3E-4A8C-9E61-2B7A1D4C8F90")

    static let challengeLifetime: TimeInterval = 60
    /// How long the helper keeps trying to join before answering. Bluetooth
    /// drops a request left unanswered for 30 seconds.
    static let joinTime: TimeInterval = 24
    /// The helper leaves a hotspot it joined once no phone has been connected
    /// for this long, so the Mac doesn't sit on cellular data.
    static let idleLimit: TimeInterval = 5 * 60

    static func seal(name: String, password: String, key: String, challenge: Data) throws -> Data {
        let plain = Data(name.utf8) + Data([0]) + Data(password.utf8)
        let box = try AES.GCM.seal(plain, using: sealingKey(key), authenticating: challenge)
        return box.combined ?? Data()
    }

    static func open(_ sealed: Data, key: String, challenge: Data) -> (name: String, password: String)? {
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(box, using: sealingKey(key), authenticating: challenge),
              let split = plain.firstIndex(of: 0),
              let name = String(data: plain[..<split], encoding: .utf8), !name.isEmpty,
              let password = String(data: plain[(split + 1)...], encoding: .utf8) else { return nil }
        return (name, password)
    }

    private static func sealingKey(_ key: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(key.utf8)),
                               info: Data("hotspot".utf8), outputByteCount: 32)
    }
}
