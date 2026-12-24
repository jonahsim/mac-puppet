// Local integration harness. The test process uses its own preferences,
// temporary grants, throwaway TLS key, and a private Unix socket. The phone
// role checks the reverse direction, then the Mac role opens the socket for
// files.py.
import Foundation
import Network

func log(_ message: String) { print(message) }

@main
struct Test {
    static var phone: FileLink?

    @MainActor
    static func main() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        let root = folder.appending(path: "share")
        var share = try FileShare(root.appending(path: "big"))
        let initial = try share.serve(FileRequest(op: .stat)).0
        precondition(initial.size == 127_000_000_000 && initial.protocol == 2)
        func refused(_ request: FileRequest, body: Data = Data(), _ codes: ShareError.Code...) {
            do { _ = try share.serve(request, body: body); fatalError("Allowed \(request)") }
            catch { precondition(codes.contains { $0 == (error as? ShareError)?.code }, "\(request): \(error)") }
        }
        refused(FileRequest(op: .write, version: initial.version, offset: 0, count: 1), body: Data([1]), .readOnly)
        refused(FileRequest(op: .read, path: "outside", ranges: [[0, 1]]), .notFound)
        share = try FileShare(root)
        share.writable = true
        for path in ["../outside", "/etc/passwd", "big\0suffix", "a//b"] {
            refused(FileRequest(op: .read, path: path, ranges: [[0, 1]]), .invalid)
        }
        refused(FileRequest(op: .read, path: "link", ranges: [[0, 1]]), .denied)
        refused(FileRequest(op: .read, path: "hard", ranges: [[0, 1]]), .denied)
        refused(FileRequest(op: .read, path: "dirlink/outside", ranges: [[0, 1]]), .denied, .notFound)
        refused(FileRequest(op: .read, path: "missing", ranges: [[0, 1]]), .notFound)
        for ranges: [[Int64]] in [[], [[0, 0]], [[-1, 1]], [[0]], [[0, Int64(FileLink.maxRead) + 1]],
                                  [[0, Int64(FileLink.maxRead)], [0, 1]], Array(repeating: [0, 1], count: 1025)] {
            refused(FileRequest(op: .read, path: "big", ranges: ranges), .invalid)
        }
        refused(FileRequest(op: .read, path: "big"), .invalid)
        refused(FileRequest(op: .read, path: "nested", ranges: [[0, 1]]), .invalid)
        refused(FileRequest(op: .write, path: "big", version: initial.version, offset: initial.size! - 1, count: 2),
                body: Data([1, 2]), .invalid)
        refused(FileRequest(op: .write, path: "big", version: initial.version, offset: 0, count: 2), body: Data([1]), .invalid)
        refused(FileRequest(op: .write, path: "big", offset: 0, count: 1), body: Data([1]), .invalid)
        refused(FileRequest(op: .read, path: "big", version: "stale", ranges: [[0, 1]]), .changed)
        let tail = try share.serve(FileRequest(op: .read, path: "random", ranges: [[0, 3], [1 << 40, 5]]))
        precondition(tail.0.counts == [3, 0] && tail.1.count == 3)
        FileShare.current = share

        let key = UUID().uuidString
        @Sendable func parameters() -> NWParameters { VideoProtocol.secureParameters(key: key, peerToPeer: false) }
        let incoming = parameters()
        incoming.requiredInterfaceType = .loopback
        let listener = try NWListener(using: incoming)
        // The Mac role, as VideoServer.greet does it.
        listener.newConnectionHandler = { connection in
            connection.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                connection.stateUpdateHandler = nil
                precondition(VideoProtocol.isSecure(connection))
                let challenge = VideoProtocol.nonce()
                connection.send(content: VideoProtocol.message(.challenge, challenge), completion: .idempotent)
                VideoProtocol.receive(on: connection, maxLength: 64) { message in
                    let length = VideoProtocol.nonceLength
                    guard let (kind, payload) = message, kind == .hello, payload.count == length + 33,
                          payload.last == VideoProtocol.Mode.files.rawValue,
                          VideoProtocol.isValid(Data(payload.dropFirst(length).prefix(32)), key: key, role: "phone",
                                                challenge, Data(payload.prefix(length))) else { fatalError("hello") }
                    let proof = VideoProtocol.proof(key: key, role: "mac", Data(payload.prefix(length)), challenge)
                    connection.send(content: VideoProtocol.message(.welcome, proof), completion: .idempotent)
                    MainActor.assumeIsolated { FileBridge.shared.adopt(connection, route: "loopback") }
                }
            }
            connection.start(queue: .main)
        }
        listener.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            let connection = NWConnection(host: "127.0.0.1", port: listener.port!, using: parameters())
            let wrong = NWConnection(host: "127.0.0.1", port: listener.port!,
                                     using: VideoProtocol.secureParameters(key: "wrong", peerToPeer: false))
            MainActor.assumeIsolated {
                FileLink.open(wrong, key: "wrong") { precondition($0 == nil) }
                FileLink.open(connection, key: key) { link in
                    guard let link else { fatalError("open") }
                    phone = link
                    reverse(link, root: root, share: share) {
                        FileBridge.shared.start(folder: folder.appending(path: "bridge"))
                    }
                }
            }
        }
        listener.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) { exit(1) }
        dispatchMain()
    }

    /// The phone's end requesting from the Mac's end, through the same share.
    @MainActor
    static func reverse(_ link: FileLink, root: URL, share: FileShare, then: @escaping () -> Void) {
        let random = try! Data(contentsOf: root.appending(path: "random"))
        link.fetch(FileRequest(op: .stat, path: "random")) { reply, _ in
            precondition(reply.size == Int64(random.count) && reply.protocol == 2, "\(reply)")
            let ranges: [[Int64]] = [[5, 10], [Int64(random.count) - 4, 100], [1 << 20, 4096], [Int64(random.count) + 9, 1]]
            link.fetch(FileRequest(op: .read, path: "random", version: reply.version, ranges: ranges)) { read, data in
                precondition(read.counts == [10, 4, 4096, 0], "\(read)")
                precondition(data == random[5..<15] + random.suffix(4) + random[(1 << 20)..<(1 << 20) + 4096])
                // A big read cancelled at once, then a small one is still answered.
                let token = link.request(FileRequest(op: .read, path: "random", ranges: [[0, 4 << 20]])) { _ in
                    fatalError("Cancelled request answered")
                }
                link.cancel(token)
                FileShare.current = nil
                link.fetch(FileRequest(op: .stat)) { reply, _ in
                    precondition(reply.code == "not_shared", "\(reply)")
                    FileShare.current = share
                    let body = Data((0..<300).map { UInt8($0 % 256) })
                    link.fetch(FileRequest(op: .write, path: "random", version: read.version, offset: 100,
                                           count: body.count), body: body) { wrote, _ in
                        precondition(wrote.error == nil && wrote.version != nil, "\(wrote)")
                        link.fetch(FileRequest(op: .read, path: "random", ranges: [[100, 300]])) { _, data in
                            precondition(data == body)
                            link.fetch(FileRequest(op: .write, path: "random", version: read.version, offset: 0,
                                                   count: 1), body: Data([1])) { stale, _ in
                                precondition(stale.code == "changed", "\(stale)")
                                print("Passed reverse direction: multi-range, cancel, write, not_shared, changed")
                                then()
                            }
                        }
                    }
                }
            }
        }
    }
}
