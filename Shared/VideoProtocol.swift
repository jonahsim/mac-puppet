import CryptoKit
import Foundation
import Network
import Security

/// Wire format between Mac Puppet Helper and the phone, for Video and Trackpad.
/// Every message is [UInt32 length][UInt8 type][payload], integers big-endian.
/// A type the receiver doesn't know closes the connection.
///
/// `screen` describes one display: the one being streamed in video mode.
/// `pointer` positions are in its points; `move` is relative and can cross
/// onto other displays. Buttons are 1 left, 2 middle, 4 right.
enum VideoProtocol {
    static let port: UInt16 = 5917
    /// Direct Wi-Fi and the phone's hotspot, which skip Tailscale.
    static let nearbyPort: UInt16 = 5918

    enum Kind: UInt8 {
        case hello = 1            // phone → Mac: [16-byte nonce][32-byte proof][UInt8 mode]
        case format = 2           // Mac → phone: [UInt16 spsLength][SPS][PPS]
        case frame = 3            // Mac → phone: [UInt32 sequence][H.264, AVCC]
        case ack = 4              // phone → Mac: [UInt32 sequence]
        case keyframeRequest = 5  // phone → Mac: empty
        case pointer = 6          // phone → Mac: [UInt16 x][UInt16 y][UInt8 buttons]
        case scroll = 7           // phone → Mac: [Int16 dx][Int16 dy], pixels
        case key = 8              // phone → Mac: [UInt32 keysym][UInt8 down]
        case screen = 9           // Mac → phone: [UInt16 width][height][cursorX][cursorY][UInt8 displays]
        case challenge = 10       // Mac → phone: [16-byte nonce]
        case welcome = 11         // Mac → phone: [proof]
        case audioFormat = 12     // Mac → phone: decoder cookie, before audio
        case audio = 13           // Mac → phone: one AAC packet
        case sound = 14           // phone → Mac: [UInt8 on]
        case volume = 15          // phone → Mac: [UInt8 percent]
        case ping = 16            // both ways: empty, so silence means a dead link
        case move = 17            // phone → Mac: [Int16 dx][Int16 dy][UInt8 buttons], points
        case nextDisplay = 18     // phone → Mac: empty; put the pointer on the next display
        case magnify = 19         // phone → Mac: [Int16 thousandths][UInt8 MagnifyPhase]
        case action = 20          // phone → Mac: [UInt8 Action]
        case macVolume = 21       // Mac → phone: [UInt8 percent, or noLevel], on change
        case brightness = 22      // phone → Mac: [UInt8 percent]
        case macBrightness = 23   // Mac → phone: [UInt8 percent, or noLevel], on change
        case watching = 24        // phone → Mac: [UInt8 on]; keyboard hidden, so capture at 60 fps
        case copy = 25            // phone asks with no payload; Mac replies with UTF-8 or empty on failure
        case paste = 26           // phone sends UTF-8; Mac replies with [UInt8 success]
        // On the file connection only (Mode.files), both ways. `id` is per requester.
        case fileRequest = 27     // requester: [UInt32 id][JSON FileRequest]
        case fileReply = 28       // responder: [UInt32 id][JSON FileReply]
        case fileData = 29        // responder: [UInt32 id][bytes of the reply]
        case fileCancel = 30      // requester: [UInt32 id]
        case fileBody = 31        // requester: [UInt32 id][bytes of a write]
        case fileAck = 32         // file connection, both ways: [UInt64 data and body bytes received so far]
        case picture = 33         // phone → Mac: [UInt8 on]; off pauses the video
    }

    static let clipboardLimit = 1 << 20

    static func clipboardData(_ text: String?) -> Data? {
        guard let text, !text.isEmpty, text.utf8.count <= clipboardLimit else { return nil }
        return Data(text.utf8)
    }

    static func clipboardText(_ data: Data) -> String? {
        guard !data.isEmpty, data.count <= clipboardLimit else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// `macVolume` or `macBrightness` when there is nothing that can be set.
    static let noLevel: UInt8 = 255

    /// A trackpad pinch. The values are the ones macOS uses for gesture phases.
    enum MagnifyPhase: UInt8 {
        case began = 1
        case changed = 2
        case ended = 4
    }

    /// Mac-wide things a multi-finger swipe asks for.
    enum Action: UInt8 {
        case spaceLeft = 0
        case spaceRight = 1
        case missionControl = 2
        case appExpose = 3
    }

    static func message(_ kind: Kind, _ payload: Data = Data()) -> Data {
        var data = Data()
        data.appendBigEndian(UInt32(payload.count + 1))
        data.append(kind.rawValue)
        data.append(payload)
        return data
    }

    /// Reads one message, then calls `handler`. Calls it with nil if the
    /// connection ends or the message is longer than `maxLength`.
    static func receive(on connection: NWConnection, maxLength: Int,
                        handler: @escaping ((Kind, Data)?) -> Void) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, _, _ in
            guard let header, header.count == 4 else { return handler(nil) }
            let length = Int(header.bigEndianUInt32())
            guard length >= 1, length <= maxLength else { return handler(nil) }
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, _ in
                guard let body, body.count == length, let kind = Kind(rawValue: body[body.startIndex]) else {
                    return handler(nil)
                }
                handler((kind, Data(body.dropFirst())))
            }
        }
    }

    // MARK: Session timing

    /// Each side pings this often, and gives up after this long with nothing
    /// at all from the other. A dead link can otherwise go unnoticed for
    /// minutes while TCP retries.
    static let pingInterval = 2.0
    static let silenceLimit = 10.0

    /// How long the phone keeps trying to get a dropped session back.
    static let reconnectWindow = 120.0

    /// What the phone asks for. In Trackpad mode the Mac captures nothing at all.
    enum Mode: UInt8 {
        case video = 0
        case trackpad = 1
        /// A second connection beside either, carrying only file sharing.
        case files = 2
    }

    // MARK: Authentication
    //
    // Each side proves it holds the shared key without sending it, so input is
    // never sent to (or accepted from) anyone else.

    static let nonceLength = 16
    static let proofLength = 32

    static func nonce() -> Data {
        Data((0..<nonceLength).map { _ in UInt8.random(in: .min ... .max) })
    }

    static func proof(key: String, role: String, _ first: Data, _ second: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(role.utf8) + first + second,
                                             using: SymmetricKey(data: Data(key.utf8))))
    }

    static func isValid(_ proof: Data, key: String, role: String, _ first: Data, _ second: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data(role.utf8) + first + second,
                                               using: SymmetricKey(data: Data(key.utf8)))
    }

    // MARK: Encryption
    //
    // Every connection, over Tailscale or not, is TLS 1.2 keyed from the access
    // key, which proves who is at each end, plus a fresh ECDHE exchange, so a
    // recording can't be decrypted later even with the key. It doesn't rely on
    // Tailscale being on.

    /// TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256. Network.framework has no
    /// TLS 1.3 with an outside key.
    private static let directSuite = tls_ciphersuite_t(rawValue: 0xCCAC)!

    /// Whether a connection agreed on the encryption above. Apple's API only
    /// adds a suite to its defaults, which include ones without the fresh
    /// exchange, so both ends must check this once ready, before using a
    /// connection. False for a connection without TLS.
    static func isSecure(_ connection: NWConnection) -> Bool {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        else { return false }
        let agreed = tls.securityProtocolMetadata
        return sec_protocol_metadata_get_negotiated_tls_protocol_version(agreed) == .TLSv12
            && sec_protocol_metadata_get_negotiated_tls_ciphersuite(agreed) == directSuite
    }

    // MARK: Direct Wi-Fi
    //
    // Phone and Mac can also talk over Apple's peer-to-peer Wi-Fi (as AirDrop
    // does), with no network, hotspot or Tailscale, or straight across the
    // phone's hotspot.

    static let directService = "_macpuppet._tcp"

    /// The peer-to-peer Wi-Fi interface, as opposed to the Wi-Fi network
    /// (both report as Wi-Fi).
    static func isPeerToPeer(_ interfaceName: String) -> Bool {
        interfaceName.hasPrefix("awdl") || interfaceName.hasPrefix("llw")
    }

    /// An iPhone hotspot hands out addresses in 172.20.10.0/28.
    static func isHotspotAddress(_ address: String) -> Bool {
        let address = address.hasPrefix("::ffff:") ? String(address.dropFirst(7)) : address
        let parts = address.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 172 && parts[1] == 20 && parts[2] == 10 && parts[3] < 16
    }

    static func secureParameters(key: String, peerToPeer: Bool = true) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let secret = HMAC<SHA256>.authenticationCode(for: Data("direct wi-fi".utf8),
                                                     using: SymmetricKey(data: Data(key.utf8)))
        let psk = Data(secret).withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("macpuppet".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, psk as __DispatchData, identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(options, directSuite)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        let parameters = NWParameters(tls: tls, tcp: tcpOptions)
        parameters.includePeerToPeer = peerToPeer
        return parameters
    }

    private static var tcpOptions: NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 15
        // Trackpad mode can be silent for long stretches; still notice a dead link.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 3
        tcp.keepaliveCount = 4
        return tcp
    }
}

extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func bigEndianUInt32() -> UInt32 {
        prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    func bigEndianUInt16(at offset: Int) -> UInt16 {
        dropFirst(offset).prefix(2).reduce(0) { $0 << 8 | UInt16($1) }
    }
}
