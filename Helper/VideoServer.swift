import Foundation
import Network
import ScreenCaptureKit
import Security

/// Listens on the Mac's Tailscale address, and for a phone nearby over
/// peer-to-peer Wi-Fi or the phone's hotspot, and streams the screen to one
/// phone at a time after it presents the access key.
final class VideoServer {
    enum Failure: Error { case noKey }

    private let queue = DispatchQueue(label: "video.server")
    let key: String
    private var listener: NWListener?
    private var nearbyListener: NWListener?
    private var stream: ScreenStream?
    private var address: String?
    private var retryTimer: DispatchSourceTimer?
    private var loggedWaiting = false
    /// Called on the main queue when a phone starts a session.
    var onPhoneConnected: (() -> Void)?

    init() throws {
        key = try Self.loadOrCreateKey()
    }

    /// Whether a phone is connected now.
    var hasPhone: Bool { queue.sync { stream?.isRunning ?? false } }

    /// Tailscale may not be up yet (say, just after login), may restart, or
    /// may change address, so keep checking and (re)open the listener.
    func start() {
        DispatchQueue.global(qos: .userInitiated).async { ScreenStream.warmUpEncoder() }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 5)
        timer.setEventHandler { [weak self] in self?.listenIfNeeded() }
        timer.resume()
        retryTimer = timer
    }

    private func listenIfNeeded() {
        listenNearbyIfNeeded()
        let current = Self.tailscaleAddress()
        if listener != nil, current == address { return }
        listener?.cancel()
        listener = nil
        address = current

        guard let current else {
            if !loggedWaiting { log("Waiting for Tailscale") }
            loggedWaiting = true
            return
        }
        loggedWaiting = false

        let parameters = VideoProtocol.secureParameters(key: key, peerToPeer: false)
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(current),
                                                     port: NWEndpoint.Port(rawValue: VideoProtocol.port)!)
        do {
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                log("Listener on \(current):\(VideoProtocol.port): \(state)")
                switch state {
                case .failed, .waiting:
                    // Drop it; the next check opens a fresh one.
                    guard let self, let listener, listener === self.listener else { return }
                    listener.cancel()
                    self.listener = nil
                default:
                    break
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            log("Could not listen: \(error)")
        }
    }

    /// Advertised to nearby devices; only connections over peer-to-peer Wi-Fi
    /// or from the phone's hotspot are let in.
    private func listenNearbyIfNeeded() {
        guard nearbyListener == nil else { return }
        do {
            let listener = try NWListener(using: VideoProtocol.secureParameters(key: key),
                                          on: NWEndpoint.Port(rawValue: VideoProtocol.nearbyPort)!)
            listener.service = NWListener.Service(type: VideoProtocol.directService)
            listener.newConnectionHandler = { [weak self] in self?.accept($0, nearby: true) }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                log("Nearby listener (direct Wi-Fi and hotspot): \(state)")
                switch state {
                case .failed, .waiting:
                    guard let self, let listener, listener === self.nearbyListener else { return }
                    listener.cancel()
                    self.nearbyListener = nil
                default:
                    break
                }
            }
            listener.start(queue: queue)
            nearbyListener = listener
        } catch {
            log("Could not listen for nearby phones: \(error)")
        }
    }

    private func accept(_ connection: NWConnection, nearby: Bool = false) {
        guard case let .hostPort(host, _) = connection.endpoint else { return connection.cancel() }
        var route = ""
        var routeName = "tailscale"
        if nearby {
            // The scope names the interface, as in fe80::1%awdl0.
            let parts = "\(host)".split(separator: "%", maxSplits: 1).map(String.init)
            if parts.count == 2, VideoProtocol.isPeerToPeer(parts[1]) {
                route = " over direct Wi-Fi"
                routeName = "direct"
            } else if VideoProtocol.isHotspotAddress(parts[0]) {
                route = " over the hotspot"
                routeName = "hotspot"
            } else {
                log("Rejected a nearby connection from outside direct Wi-Fi and the hotspot")
                return connection.cancel()
            }
        } else if !Self.isTailscale("\(host)") {
            log("Rejected non-Tailscale connection")
            return connection.cancel()
        }
        // Authentication must finish promptly; nothing is captured before it does.
        let timeout = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)

        // Nothing happens for a peer until the connection is up, which means it
        // has proved the access key to TLS.
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, case .ready = state else { return }
            connection.stateUpdateHandler = nil
            if !VideoProtocol.isSecure(connection) {
                log("Rejected a connection without the expected encryption")
                return connection.cancel()
            }
            self.greet(connection, route: route, routeName: routeName, timeout: timeout)
        }
        connection.start(queue: queue)
    }

    private func greet(_ connection: NWConnection, route: String, routeName: String, timeout: DispatchWorkItem) {
        // Ask for the display list while the handshake runs. This only lists;
        // nothing is captured before authentication.
        let listing = CGPreflightScreenCaptureAccess() ? Task {
            try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } : nil

        let challenge = VideoProtocol.nonce()
        connection.send(content: VideoProtocol.message(.challenge, challenge), completion: .idempotent)
        VideoProtocol.receive(on: connection, maxLength: 64) { [weak self] message in
            timeout.cancel()
            let length = VideoProtocol.nonceLength
            let proofEnd = length + VideoProtocol.proofLength
            guard let self, let (kind, payload) = message, kind == .hello, payload.count == proofEnd + 1,
                  let mode = VideoProtocol.Mode(rawValue: payload[payload.startIndex + proofEnd]),
                  VideoProtocol.isValid(Data(payload.dropFirst(length).prefix(VideoProtocol.proofLength)),
                                        key: self.key, role: "phone",
                                        challenge, Data(payload.prefix(length))) else {
                log("Rejected connection: wrong or missing key")
                return connection.cancel()
            }
            let proof = VideoProtocol.proof(key: self.key, role: "mac", Data(payload.prefix(length)), challenge)
            connection.send(content: VideoProtocol.message(.welcome, proof), completion: .idempotent)
            if mode == .files {
                // Beside the phone's session, never replacing it.
                listing?.cancel()
                log("File connection opened\(route)")
                DispatchQueue.main.async { FileBridge.shared.adopt(connection, route: routeName) }
                return
            }
            log("Phone connected\(route)")
            DispatchQueue.main.async { self.onPhoneConnected?() }
            self.stream?.stop()
            let stream = ScreenStream(connection: connection, mode: mode, listing: listing)
            self.stream = stream
            stream.start()
        }
    }

    // MARK: Setup

    private static func loadOrCreateKey() throws -> String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let file = support.appendingPathComponent(SetupState.keyPaths[0])
        let folder = file.deletingLastPathComponent()
        if let existing = try? String(contentsOf: file, encoding: .utf8), existing.count == 32 {
            return existing
        }
        let legacyFile = support.appendingPathComponent(SetupState.keyPaths[1])
        let key: String
        if let existing = try? String(contentsOf: legacyFile, encoding: .utf8), existing.count == 32 {
            key = existing
        } else {
            var bytes = [UInt8](repeating: 0, count: 16)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw Failure.noKey
            }
            key = bytes.map { String(format: "%02x", $0) }.joined()
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: file.path, contents: Data(key.utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw Failure.noKey
        }
        return key
    }

    /// Tailscale hands out addresses in 100.64.0.0/10.
    private static func isTailscale(_ address: String) -> Bool {
        let parts = address.split(separator: "%")[0].split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    static func tailscaleAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        for item in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let interface = item?.pointee, let socket = interface.ifa_addr,
                  socket.pointee.sa_family == UInt8(AF_INET),
                  String(cString: interface.ifa_name).hasPrefix("utun") else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socket, socklen_t(socket.pointee.sa_len), &name, socklen_t(name.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(cString: name)
            if isTailscale(address) { return address }
        }
        return nil
    }
}
