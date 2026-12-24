import Foundation
import Network

/// File sharing over its own connection (Mode.files), so file bytes never wait
/// behind video and video never waits behind them. Both ends request and serve
/// at once. Many requests share the link; small ones overtake bulk transfers.
/// All state lives on main, apart from the coordinated filesystem work.
@MainActor
final class FileLink {
    nonisolated static let protocolVersion = 2
    nonisolated static let chunk = 16 << 10
    nonisolated static let maxFrame = 1 << 20
    nonisolated static let maxRanges = 1024
    nonisolated static let maxRead = 4 << 20
    nonisolated static let maxWrite = 262_144
    /// Unanswered requests on the wire; the rest wait their turn here.
    nonisolated static let inFlight = 16
    nonisolated static let queueLimit = 1024
    /// Only a misbehaving peer has more than this in service at once.
    nonisolated static let serviceLimit = 64
    /// Data sent and not yet acknowledged by the far end is held to what the
    /// link delivers in one round trip plus this many seconds. More would only
    /// queue below us, where a small reply or a cancel waits behind it, and
    /// over a relay it made stalls longer: 0.1 carried more than 0.25 or 1.
    private static let slack = 0.1
    private static let maxWindow = 4 << 20
    private static let farPace = Double(1 << 20)

    enum Part {
        case reply(FileReply, more: Int)
        case data(Data, more: Int)
    }

    private static let io = DispatchQueue(label: "files.io", qos: .userInitiated, attributes: .concurrent)
    private let connection: NWConnection
    private var running = false
    private var closed = false
    var onClose: (() -> Void)?

    private struct Call {
        var request: FileRequest
        var body: Data
        var handler: (Part) -> Void
        var sent = false
        /// Data bytes still to come, once the reply has said how many.
        var remaining: Int?
    }
    private var nextID: UInt32 = 0
    private var calls: [UInt32: Call] = [:]
    private var waiting: [UInt32] = []
    private var unanswered = 0

    private enum Work {
        case receiving(FileRequest, Data)
        case working(UInt64)
    }
    private var work: [UInt32: Work] = [:]
    private var jobs: UInt64 = 0

    private struct Stream {
        let kind: VideoProtocol.Kind
        let id: UInt32
        let data: Data
        var sent = 0
        var remaining: Int { data.count - sent }
    }
    private var streams: [UInt64: Stream] = [:]
    private var sentBytes: UInt64 = 0
    private var ackedBytes: UInt64 = 0
    private var heardBytes: UInt64 = 0
    /// Chunks awaiting acknowledgement, oldest first. `acked`: the total
    /// acknowledged when it left. `alone`: nothing else was in flight.
    private var flights: [(end: UInt64, bytes: Int, sent: DispatchTime, acked: UInt64, alone: Bool)] = []
    /// Bytes a second that data goes out at, and how much more to try each
    /// round trip that the link keeps up: double until the first cut, then a
    /// fifth while the window is modest, then a twentieth. A relay gives no
    /// warning: delay stays flat, then past what it carries everything is lost
    /// and the link (the session's too) stalls for seconds. Faster regrowth
    /// only outran the connection underneath and was cut again.
    private var rate = 0.0
    private var hasCut = false
    private var lastCut = DispatchTime.now()
    private var gain: Double { window >= 256 << 10 ? 1.05 : hasCut ? 1.2 : 2 }
    /// Bytes that may go out now, refilled at `pace`, so a transfer is a steady
    /// flow. A whole window sent at once is enough to stall a relay.
    private var credit = 0.0
    private var creditAt = DispatchTime.now()
    private var paceScheduled = false
    /// Round trips measured with no data in flight either way, so they hold no
    /// queueing. A window sized from queued ones would grow without end.
    private var quiet: [Double] = []

    private var heartbeat: DispatchSourceTimer?
    private var lastHeard = DispatchTime.now()
    private var ping: (id: UInt32, sent: DispatchTime, quiet: Bool, heard: UInt64)?
    private var samples: [Double] = []

    init(_ connection: NWConnection) { self.connection = connection }

    /// Seconds, from the latest round trips with nothing else in flight, or
    /// failing those the smallest recent one, which a transfer may inflate.
    var roundTrip: Double? { quiet.min() ?? samples.min() }

    func start() {
        guard !running, !closed else { return }
        running = true
        lastHeard = .now()
        Self.listen(connection) { [weak self] message in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(message) } }
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: VideoProtocol.pingInterval)
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.beat() } }
        timer.resume()
        heartbeat = timer
    }

    func stop() {
        guard !closed else { return }
        closed = true
        running = false
        heartbeat?.cancel()
        heartbeat = nil
        connection.cancel()
        let pending = calls.sorted { $0.key < $1.key }
        calls = [:]
        waiting = []
        work = [:]
        streams = [:]
        flights = []
        for (_, call) in pending {
            call.handler(.reply(FileReply(error: "Disconnected. Verify any pending write.",
                                          code: ShareError.Code.disconnected.rawValue), more: 0))
        }
        let close = onClose
        onClose = nil
        close?()
    }

    // MARK: Requester

    /// Calls `handler` on main: once with the reply and how many data bytes
    /// are still to come, then once per chunk. The request is over when `more`
    /// is 0, or when a `.reply` with an error arrives (that can also happen
    /// after data started, with more 0).
    @discardableResult
    func request(_ request: FileRequest, body: Data = Data(), handler: @escaping (Part) -> Void) -> UInt32 {
        nextID &+= 1
        let id = nextID
        func refuse(_ message: String, _ code: ShareError.Code) -> UInt32 {
            let reply = FileReply(error: message, code: code.rawValue)
            DispatchQueue.main.async { handler(.reply(reply, more: 0)) }
            return id
        }
        guard running else { return refuse("Disconnected. Verify any pending write.", .disconnected) }
        guard request.op != .ping, request.op != .link,
              request.op == .write ? request.count == body.count : body.isEmpty
        else { return refuse("Invalid request.", .invalid) }
        guard waiting.count < Self.queueLimit else { return refuse("Too many file requests waiting.", .busy) }
        calls[id] = Call(request: request, body: Data(body), handler: handler)
        waiting.append(id)
        sendRequests()
        return id
    }

    /// No further handler calls for `token`.
    func cancel(_ token: UInt32) {
        guard let call = calls.removeValue(forKey: token) else { return }
        guard call.sent else { return waiting.removeAll { $0 == token } }
        streams[Self.key(.fileBody, token)] = nil
        unanswered -= 1
        if running { connection.send(content: VideoProtocol.message(.fileCancel, Self.id(token)), completion: .idempotent) }
        sendRequests()
    }

    /// Collects the data: completion(reply, data).
    func fetch(_ request: FileRequest, body: Data = Data(), completion: @escaping (FileReply, Data) -> Void) {
        var reply = FileReply()
        var data = Data()
        self.request(request, body: body) { part in
            switch part {
            case .reply(let first, let more):
                reply = first
                if more == 0 { completion(reply, data) }
            case .data(let chunk, let more):
                data.append(chunk)
                if more == 0 { completion(reply, data) }
            }
        }
    }

    private func sendRequests() {
        while running, unanswered < Self.inFlight, !waiting.isEmpty {
            let id = waiting.removeFirst()
            guard let call = calls[id] else { continue }
            guard let json = try? Self.encode(call.request), json.count <= Self.maxFrame - 5 else {
                calls[id] = nil
                call.handler(.reply(FileReply(error: "Request too large.", code: ShareError.Code.invalid.rawValue), more: 0))
                continue
            }
            calls[id]?.sent = true
            unanswered += 1
            connection.send(content: VideoProtocol.message(.fileRequest, Self.id(id) + json), completion: .idempotent)
            if !call.body.isEmpty {
                streams[Self.key(.fileBody, id)] = Stream(kind: .fileBody, id: id, data: call.body)
                pump()
            }
        }
    }

    private func finish(_ id: UInt32, with part: Part) {
        guard let call = calls.removeValue(forKey: id) else { return }
        streams[Self.key(.fileBody, id)] = nil
        unanswered -= 1
        call.handler(part)
        sendRequests()
    }

    private func replied(_ id: UInt32, _ json: Data) {
        guard let reply = try? JSONDecoder().decode(FileReply.self, from: json) else { return stop() }
        if let ping, ping.id == id {
            let took = Self.seconds(since: ping.sent)
            samples = (samples + [took]).suffix(8)
            if ping.quiet, isQuiet, ping.heard == heardBytes { quiet = (quiet + [took]).suffix(8) }
            self.ping = nil
            return
        }
        guard let call = calls[id], call.sent else { return }
        if reply.error != nil { return finish(id, with: .reply(reply, more: 0)) }
        guard call.remaining == nil else { return }
        let counts = reply.counts ?? []
        guard counts.allSatisfy({ $0 >= 0 }) else { return stop() }
        let more = counts.reduce(0, +)
        if more == 0 { return finish(id, with: .reply(reply, more: 0)) }
        calls[id]?.remaining = more
        call.handler(.reply(reply, more: more))
    }

    private func arrived(_ id: UInt32, _ data: Data) {
        guard let call = calls[id], let remaining = call.remaining else { return }
        guard data.count <= remaining else { return stop() }
        let more = remaining - data.count
        if more == 0 { return finish(id, with: .data(data, more: 0)) }
        calls[id]?.remaining = more
        call.handler(.data(data, more: more))
    }

    // MARK: Responder

    private func requested(_ id: UInt32, _ json: Data) {
        guard work.count + streams.count < Self.serviceLimit else {
            return reply(id, FileReply(error: "Too many file requests at once.", code: ShareError.Code.busy.rawValue))
        }
        guard work[id] == nil, let request = try? JSONDecoder().decode(FileRequest.self, from: json) else {
            return reply(id, FileReply(ShareError("Invalid request.", .invalid)))
        }
        switch request.op {
        case .ping: reply(id, FileReply())
        case .link: reply(id, FileReply(ShareError("Invalid request.", .invalid)))
        case .write:
            guard let count = request.count, (1...Self.maxWrite).contains(count) else {
                return reply(id, FileReply(ShareError("Overwrite 1–\(Self.maxWrite) bytes.", .invalid)))
            }
            work[id] = .receiving(request, Data())
        default: serve(id, request, body: Data())
        }
    }

    private func bodyArrived(_ id: UInt32, _ data: Data) {
        guard case .receiving(let request, var body) = work[id] else { return }
        body.append(data)
        guard let count = request.count, body.count <= count else { return stop() }
        if body.count == count { serve(id, request, body: body) } else { work[id] = .receiving(request, body) }
    }

    private func serve(_ id: UInt32, _ request: FileRequest, body: Data) {
        jobs += 1
        let job = jobs
        work[id] = .working(job)
        let share = FileShare.current
        Self.io.async {
            let result: (FileReply, Data)
            do {
                guard let share else { throw ShareError("No item shared on this device.", .notShared) }
                result = try share.serve(request, body: body)
            } catch { result = (FileReply(error), Data()) }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.running, case .working(job) = self.work[id] else { return }
                    self.work[id] = nil
                    self.reply(id, result.0)
                    guard !result.1.isEmpty else { return }
                    self.streams[Self.key(.fileData, id)] = Stream(kind: .fileData, id: id, data: result.1)
                    self.pump()
                }
            }
        }
    }

    private func reply(_ id: UInt32, _ reply: FileReply) {
        guard running, let json = try? Self.encode(reply) else { return }
        connection.send(content: VideoProtocol.message(.fileReply, Self.id(id) + json), completion: .idempotent)
    }

    private func cancelled(_ id: UInt32) {
        work[id] = nil
        streams[Self.key(.fileData, id)] = nil
    }

    // MARK: Connection

    private var isQuiet: Bool { sentBytes == ackedBytes && streams.isEmpty }

    /// Never below the smallest window each round trip. Nil until one is
    /// measured. Held to `farPace` on a long route: there, going past what the
    /// link carries costs every connection on it a stall of many seconds, and
    /// nothing short of the stall shows where that point is. A relay over
    /// cellular carried 2 MiB a second, then stalled for 30 seconds.
    private var pace: Double? {
        quiet.min().map { min(max(rate, Double(2 * Self.chunk) / max($0, 0.001)), $0 > 0.1 ? Self.farPace : .infinity) }
    }

    /// Unacknowledged data bytes allowed: what `pace` puts in flight, and
    /// `slack` more. Anything above that would queue below us, where a small
    /// reply or a cancel waits behind it.
    private var window: Int {
        guard let pace, let floor = quiet.min() else { return 2 * Self.chunk }
        return max(2 * Self.chunk, Int(min(pace * (floor + Self.slack), Double(Self.maxWindow))))
    }

    /// Sends the next chunk of whichever stream has the least left.
    private func pump() {
        while running, Int(sentBytes - ackedBytes) < window,
              let (key, stream) = streams.min(by: { $0.value.remaining < $1.value.remaining }) {
            if let pace {
                credit = min(max(Double(Self.chunk), pace * 0.01), credit + pace * Self.seconds(since: creditAt))
                creditAt = .now()
                if credit < 0 {
                    guard !paceScheduled else { return }
                    paceScheduled = true
                    return DispatchQueue.main.asyncAfter(deadline: .now() + -credit / pace) { [weak self] in
                        MainActor.assumeIsolated {
                            self?.paceScheduled = false
                            self?.pump()
                        }
                    }
                }
            }
            let end = min(stream.sent + Self.chunk, stream.data.count)
            credit -= Double(end - stream.sent)
            if end == stream.data.count { streams[key] = nil } else { streams[key]?.sent = end }
            let alone = sentBytes == ackedBytes
            sentBytes += UInt64(end - stream.sent)
            flights.append((sentBytes, end - stream.sent, .now(), ackedBytes, alone))
            let payload = Self.id(stream.id) + stream.data.subdata(in: stream.sent..<end)
            connection.send(content: VideoProtocol.message(stream.kind, payload), completion: .contentProcessed { [weak self] error in
                guard error != nil else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.stop() } }
            })
        }
    }

    /// The far end has taken `payload`'s count of data bytes in all.
    private func acknowledged(_ payload: Data) {
        let total = payload.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard payload.count == 8, total <= sentBytes else { return stop() }
        guard total > ackedBytes else { return }
        ackedBytes = total
        while let flight = flights.first, flight.end <= total {
            flights.removeFirst()
            let took = Self.seconds(since: flight.sent)
            if flight.alone { quiet = (quiet + [took]).suffix(8) }
            guard let pace, let floor = quiet.min(), took > 0 else { continue }
            if took > floor * 1.5 + 0.04 {
                // Late with other data in flight: we are sending more than gets through.
                guard !flight.alone, Self.seconds(since: lastCut) >= took else { continue }
                rate = pace * 0.7
                lastCut = .now()
                hasCut = true
            } else if Double(total - flight.acked) / took >= pace * (gain == 2 ? 0.7 : 0.8) {
                // What arrives while a chunk is in flight was sent before the latest
                // increases, so it is under `pace` even when the link keeps up.
                rate = pace * pow(gain, min(1, Double(flight.bytes) / (pace * max(floor, 0.001))))
            }
        }
        pump()
    }

    private func received(_ message: (VideoProtocol.Kind, Data)?) {
        guard running else { return }
        guard let (kind, payload) = message, payload.count >= 4 else { return stop() }
        lastHeard = .now()
        if kind == .fileAck { return acknowledged(payload) }
        let id = payload.prefix(4).bigEndianUInt32()
        let rest = Data(payload.dropFirst(4))
        switch kind {
        case .fileRequest: requested(id, rest)
        case .fileReply: replied(id, rest)
        case .fileData, .fileBody:
            // Counted even when nobody wants them any more: the sender's window depends on it.
            heardBytes += UInt64(rest.count)
            var total = Data()
            total.appendBigEndian(heardBytes)
            connection.send(content: VideoProtocol.message(.fileAck, total), completion: .idempotent)
            if kind == .fileData { arrived(id, rest) } else { bodyArrived(id, rest) }
        case .fileCancel: cancelled(id)
        default: break
        }
    }

    private func beat() {
        guard running else { return }
        let silent = Double(DispatchTime.now().uptimeNanoseconds - lastHeard.uptimeNanoseconds) / 1e9
        if silent > VideoProtocol.silenceLimit { return stop() }
        guard ping == nil, let json = try? Self.encode(FileRequest(op: .ping)) else { return }
        nextID &+= 1
        ping = (nextID, .now(), isQuiet, heardBytes)
        connection.send(content: VideoProtocol.message(.fileRequest, Self.id(nextID) + json), completion: .idempotent)
    }

    private nonisolated static func listen(_ connection: NWConnection,
                                           _ deliver: @escaping ((VideoProtocol.Kind, Data)?) -> Void) {
        VideoProtocol.receive(on: connection, maxLength: maxFrame) { message in
            deliver(message)
            if message != nil { listen(connection, deliver) }
        }
    }

    private nonisolated static func seconds(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
    }

    private static func key(_ kind: VideoProtocol.Kind, _ id: UInt32) -> UInt64 { UInt64(kind.rawValue) << 32 | UInt64(id) }

    private static func id(_ id: UInt32) -> Data {
        var data = Data()
        data.appendBigEndian(id)
        return data
    }

    nonisolated static func encode<T: Encodable>(_ message: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(message)
    }

    // MARK: Opening

    /// Starts `connection` on main, checks VideoProtocol.isSecure once ready
    /// (nothing may be sent before it passes), answers the Mac's challenge with
    /// hello in Mode.files, verifies the welcome, and hands back a started
    /// link, or nil on any failure (the connection is then cancelled). Gives
    /// up after 15 s.
    static func open(_ connection: NWConnection, key: String, completion: @escaping (FileLink?) -> Void) {
        var done = false
        let clientNonce = VideoProtocol.nonce()
        func finish(_ link: FileLink?) {
            guard !done else { return }
            done = true
            connection.stateUpdateHandler = nil
            if let link {
                link.start()
            } else {
                connection.cancel()
            }
            completion(link)
        }
        func handshake() {
            VideoProtocol.receive(on: connection, maxLength: 64) { message in
                MainActor.assumeIsolated {
                    guard !done, let (kind, serverNonce) = message, kind == .challenge,
                          serverNonce.count == VideoProtocol.nonceLength else { return finish(nil) }
                    let proof = VideoProtocol.proof(key: key, role: "phone", serverNonce, clientNonce)
                    let hello = clientNonce + proof + Data([VideoProtocol.Mode.files.rawValue])
                    connection.send(content: VideoProtocol.message(.hello, hello), completion: .idempotent)
                    VideoProtocol.receive(on: connection, maxLength: 64) { message in
                        MainActor.assumeIsolated {
                            guard !done, let (kind, payload) = message, kind == .welcome,
                                  VideoProtocol.isValid(payload, key: key, role: "mac", clientNonce, serverNonce)
                            else { return finish(nil) }
                            finish(FileLink(connection))
                        }
                    }
                }
            }
        }
        connection.stateUpdateHandler = { state in
            MainActor.assumeIsolated {
                switch state {
                case .ready:
                    connection.stateUpdateHandler = nil
                    guard VideoProtocol.isSecure(connection) else { return finish(nil) }
                    handshake()
                case .waiting, .failed, .cancelled: finish(nil)
                default: break
                }
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { MainActor.assumeIsolated { finish(nil) } }
    }
}
