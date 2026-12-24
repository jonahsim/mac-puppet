// Checks the encryption of the helper connection over loopback.
// Run with ./Tests/tls.sh.
import CryptoKit
import Foundation
import Network
import Security

setvbuf(stdout, nil, _IONBF, 0)
let queue = DispatchQueue(label: "test")
var failures = 0

func check(_ name: String, _ passed: Bool) {
    print(passed ? "ok    \(name)" : "FAIL  \(name)")
    if !passed { failures += 1 }
}

/// What each end saw: whether it came up, passed `isSecure`, and got the
/// other's message.
struct Result {
    var clientUp = false, clientSecure = false, serverSecure = false
    var serverGot = false
}

func connect(server: NWParameters, client: NWParameters) -> Result {
    var result = Result()
    let done = DispatchSemaphore(value: 0)
    let listener = try! NWListener(using: server, on: .any)
    var accepted: [NWConnection] = []
    var outgoing: NWConnection?
    listener.newConnectionHandler = { connection in
        accepted.append(connection)
        connection.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            result.serverSecure = VideoProtocol.isSecure(connection)
            connection.receive(minimumIncompleteLength: 5, maximumLength: 5) { data, _, _, _ in
                result.serverGot = data == Data("hello".utf8)
                done.signal()
            }
        }
        connection.start(queue: queue)
    }
    listener.stateUpdateHandler = { state in
        guard case .ready = state else { return }
        let connection = NWConnection(host: "127.0.0.1", port: listener.port!, using: client)
        outgoing = connection
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                result.clientUp = true
                result.clientSecure = VideoProtocol.isSecure(connection)
                connection.send(content: Data("hello".utf8), completion: .idempotent)
            case .waiting, .failed:
                done.signal()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }
    listener.start(queue: queue)
    _ = done.wait(timeout: .now() + 3)
    listener.cancel()
    outgoing?.cancel()
    accepted.forEach { $0.cancel() }
    return queue.sync { result }
}

func secure(_ key: String) -> NWParameters { VideoProtocol.secureParameters(key: key, peerToPeer: false) }

/// The same key, but only Apple's default suites: no fresh key exchange.
func withoutForwardSecrecy(_ key: String) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    let secret = HMAC<SHA256>.authenticationCode(for: Data("direct wi-fi".utf8),
                                                 using: SymmetricKey(data: Data(key.utf8)))
    let psk = Data(secret).withUnsafeBytes { DispatchData(bytes: $0) }
    let identity = Data("macpuppet".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(options, psk as __DispatchData, identity as __DispatchData)
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
    return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
}

let right = String(repeating: "a1", count: 16), wrong = String(repeating: "b2", count: 16)

let good = connect(server: secure(right), client: secure(right))
check("same key: connects and delivers", good.clientUp && good.serverGot)
check("same key: both ends see the forward-secret suite", good.clientSecure && good.serverSecure)

let stranger = connect(server: secure(right), client: secure(wrong))
check("wrong key: no connection", !stranger.clientUp && !stranger.serverGot)

let impostor = connect(server: secure(wrong), client: secure(right))
check("server without the key: no connection", !impostor.clientUp && !impostor.serverGot)

let plain = connect(server: secure(right), client: NWParameters.tcp)
check("no TLS: nothing gets through", !plain.serverGot)

let weakPhone = connect(server: secure(right), client: withoutForwardSecrecy(right))
check("weaker client: connects, then the server's check refuses it", weakPhone.clientUp && !weakPhone.serverSecure)

let weakMac = connect(server: withoutForwardSecrecy(right), client: secure(right))
check("weaker server: connects, then the client's check refuses it", weakMac.clientUp && !weakMac.clientSecure)

print(failures == 0 ? "All passed." : "\(failures) failed.")
exit(failures == 0 ? 0 : 1)
