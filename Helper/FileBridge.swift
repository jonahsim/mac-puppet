import AppKit
import Network

/// The phone's file link, and a Unix socket for local tools in a private
/// directory, never on a TCP port. Each client connection carries any number
/// of requests at once, framed [UInt32 length][UInt8 kind][UInt32 id][body]
/// both ways, with the kinds of the file connection; ids are the client's.
@MainActor
final class FileBridge: NSObject, NSMenuDelegate {
    static let shared = FileBridge()
    private(set) var phone: FileLink?
    private var route: String?
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]

    private final class Client {
        let connection: NWConnection
        /// The phone's token for each of this client's unfinished requests.
        var forwarded: [UInt32: (link: FileLink, token: UInt32)] = [:]
        var writes: [UInt32: (request: FileRequest, body: Data)] = [:]
        init(_ connection: NWConnection) { self.connection = connection }
    }

    func adopt(_ connection: NWConnection, route: String) {
        phone?.stop()
        let link = FileLink(connection)
        link.onClose = { [weak self, weak link] in
            guard let self, let link, link === self.phone else { return }
            self.phone = nil
            self.route = nil
            log("File connection closed")
        }
        phone = link
        self.route = route
        link.start()
    }

    func start(folder: URL = URL.applicationSupportDirectory.appending(path: "Mac Puppet Helper/files")) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            let socket = folder.appending(path: "control.sock")
            var info = stat()
            if lstat(socket.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFSOCK else { throw ShareError("Socket path occupied.", .io) }
                try FileManager.default.removeItem(at: socket)
            }
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .unix(path: socket.path)
            let server = try NWListener(using: parameters)
            server.stateUpdateHandler = { if case .failed(let error) = $0 { log("File bridge: \(error)") } }
            server.newConnectionHandler = { client in
                MainActor.assumeIsolated { self.accept(client) }
            }
            server.start(queue: .main)
            listener = server
        } catch { log("File bridge: \(error)") }
    }

    private func accept(_ connection: NWConnection) {
        guard clients.count < 16 else { return connection.cancel() }
        let client = Client(connection)
        let key = ObjectIdentifier(connection)
        clients[key] = client
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: MainActor.assumeIsolated { self.drop(key) }
            default: break
            }
        }
        connection.start(queue: .main)
        read(connection)
    }

    /// Cancels whatever the client still waits for, so the link is free at once.
    private func drop(_ key: ObjectIdentifier) {
        guard let client = clients.removeValue(forKey: key) else { return }
        for (link, token) in client.forwarded.values { link.cancel(token) }
        client.forwarded = [:]
        client.writes = [:]
        client.connection.cancel()
    }

    private func read(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, _, _ in
            MainActor.assumeIsolated {
                guard let header, header.count == 4 else { return self.drop(ObjectIdentifier(connection)) }
                let length = Int(header.bigEndianUInt32())
                guard (1...FileLink.maxFrame).contains(length) else { return self.drop(ObjectIdentifier(connection)) }
                connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, _ in
                    MainActor.assumeIsolated {
                        guard let received = body, received.count == length,
                              let client = self.clients[ObjectIdentifier(connection)]
                        else { return self.drop(ObjectIdentifier(connection)) }
                        let body = Data(received)
                        guard length >= 5, let kind = VideoProtocol.Kind(rawValue: body[0]),
                              self.handle(client, kind, body.dropFirst().prefix(4).bigEndianUInt32(), Data(body.dropFirst(5)))
                        else { return self.drop(ObjectIdentifier(connection)) }
                        self.read(connection)
                    }
                }
            }
        }
    }

    /// False for a malformed frame.
    private func handle(_ client: Client, _ kind: VideoProtocol.Kind, _ id: UInt32, _ body: Data) -> Bool {
        switch kind {
        case .fileRequest:
            guard client.forwarded[id] == nil, client.writes[id] == nil else { return false }
            guard let request = try? JSONDecoder().decode(FileRequest.self, from: body) else {
                send(client, id, FileReply(ShareError("Invalid request.", .invalid)))
                return true
            }
            if request.op == .link { return send(client, id, linkReply()) }
            guard phone != nil else {
                return send(client, id, FileReply(error: "Connect your iPhone first.", code: ShareError.Code.disconnected.rawValue))
            }
            if request.op == .write {
                guard let count = request.count, (1...FileLink.maxWrite).contains(count) else {
                    return send(client, id, FileReply(ShareError("Overwrite 1–\(FileLink.maxWrite) bytes.", .invalid)))
                }
                client.writes[id] = (request, Data())
            } else {
                forward(client, id, request, body: Data())
            }
        case .fileBody:
            guard var write = client.writes[id] else { return true }
            write.body.append(body)
            guard write.body.count <= write.request.count ?? 0 else { return false }
            if write.body.count == write.request.count {
                client.writes[id] = nil
                forward(client, id, write.request, body: write.body)
            } else {
                client.writes[id] = write
            }
        case .fileCancel:
            client.writes[id] = nil
            if let entry = client.forwarded.removeValue(forKey: id) { entry.link.cancel(entry.token) }
        default:
            return false
        }
        return true
    }

    private func forward(_ client: Client, _ id: UInt32, _ request: FileRequest, body: Data) {
        guard let phone else {
            send(client, id, FileReply(error: "Connect your iPhone first.", code: ShareError.Code.disconnected.rawValue))
            return
        }
        let token = phone.request(request, body: body) { [weak self, weak client] part in
            guard let self, let client else { return }
            switch part {
            case .reply(let reply, let more):
                if more == 0 { client.forwarded[id] = nil }
                self.send(client, id, reply)
            case .data(let data, let more):
                if more == 0 { client.forwarded[id] = nil }
                self.frame(client, .fileData, id, data)
            }
        }
        client.forwarded[id] = (phone, token)
    }

    private func linkReply() -> FileReply {
        var reply = FileReply(protocol: FileLink.protocolVersion, connected: phone != nil)
        if let phone {
            reply.route = route
            reply.rtt = phone.roundTrip
        }
        reply.limits = .init(ranges: FileLink.maxRanges, bytes: FileLink.maxRead, inFlight: FileLink.inFlight, hops: 2)
        return reply
    }

    @discardableResult
    private func send(_ client: Client, _ id: UInt32, _ reply: FileReply) -> Bool {
        frame(client, .fileReply, id, (try? FileLink.encode(reply)) ?? Data())
        return true
    }

    private func frame(_ client: Client, _ kind: VideoProtocol.Kind, _ id: UInt32, _ body: Data) {
        var data = Data()
        data.appendBigEndian(UInt32(body.count + 5))
        data.append(kind.rawValue)
        data.appendBigEndian(id)
        data.append(body)
        client.connection.send(content: data, completion: .idempotent)
    }

    func menuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "File Sharing", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.delegate = self
        item.submenu = menu
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        if let phone {
            add("iPhone linked" + (phone.roundTrip.map { " · \(Int(($0 * 1000).rounded())) ms" } ?? ""), nil)
        } else {
            add("iPhone not linked", nil)
        }
        menu.addItem(.separator())
        if let share = FileShare.current {
            add(share.name, nil)
            add("Allow iPhone Edits", #selector(toggleWrites))
            menu.items.last?.state = share.writable ? .on : .off
            add("Stop Sharing", #selector(clear))
            menu.addItem(.separator())
        }
        add("Share Folder with iPhone…", #selector(choose))
    }

    @objc private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "Share Read-Only"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { FileShare.current = try FileShare(url) }
        catch { NSAlert(error: error).runModal() }
    }

    @objc private func clear() { FileShare.current = nil }
    @objc private func toggleWrites() { FileShare.current?.writable.toggle() }
}
