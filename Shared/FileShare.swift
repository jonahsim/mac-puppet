import Foundation

struct ShareError: LocalizedError {
    /// Sent as `code` so clients need not match on the message.
    enum Code: String {
        case busy, disconnected, changed, denied, invalid, io
        case notShared = "not_shared", notFound = "not_found", readOnly = "read_only"
    }
    let message: String
    let code: Code
    init(_ message: String, _ code: Code) {
        self.message = message
        self.code = code
    }
    var errorDescription: String? { message }
}

struct FileRequest: Codable {
    enum Operation: String, Codable { case stat, list, read, write, ping, link }
    var op: Operation
    var path = ""
    var version: String?
    /// `list`: first entry; `write`: position.
    var offset: Int64?
    /// `read`: [[offset, count], ...], each optionally with hops (see `perform`).
    var ranges: [[Int64]]?
    /// `write`: how many body bytes follow.
    var count: Int?
}

extension FileRequest {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        op = try values.decode(Operation.self, forKey: .op)
        path = try values.decodeIfPresent(String.self, forKey: .path) ?? ""
        version = try values.decodeIfPresent(String.self, forKey: .version)
        offset = try values.decodeIfPresent(Int64.self, forKey: .offset)
        ranges = try values.decodeIfPresent([[Int64]].self, forKey: .ranges)
        count = try values.decodeIfPresent(Int.self, forKey: .count)
    }
}

struct FileReply: Codable {
    struct Limits: Codable {
        var ranges: Int
        var bytes: Int
        var inFlight: Int
        /// Pointers a read range may follow.
        var hops: Int
    }
    var error: String?
    var code: String?
    var `protocol`: Int?
    var name: String?
    var directory: Bool?
    var size: Int64?
    var version: String?
    var writable: Bool?
    var entries: [String]?
    var next: Int64?
    /// `read`: bytes sent per range, pointers included, short only at the end of the file.
    var counts: [Int]?
    // The helper's own answer to `link`.
    var connected: Bool?
    var route: String?
    var rtt: Double?
    var limits: Limits?
}

extension FileReply {
    init(_ error: Error) {
        self.init(error: error.localizedDescription, code: ((error as? ShareError)?.code ?? .io).rawValue)
    }
}

/// One explicit grant. Replacing the bookmark also clears write permission.
struct FileShare: Codable {
    private let bookmark: Data
    let name: String
    var writable = false

    static var current: FileShare? {
        get {
            guard let data = UserDefaults.standard.data(forKey: "fileShare") else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }
        set {
            UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "fileShare")
        }
    }

    init(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        name = url.lastPathComponent
        bookmark = try url.bookmarkData(options: .minimalBookmark)
    }

    func serve(_ request: FileRequest, body: Data = Data()) throws -> (FileReply, Data) {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: .withoutUI,
                                 relativeTo: nil, bookmarkDataIsStale: &stale), !stale
        else { throw ShareError("Select the shared item again.", .notShared) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let writing = request.op == .write
        guard !writing || writable else { throw ShareError("This share is read-only.", .readOnly) }
        var result: Result<(FileReply, Data), Error>?
        var error: NSError?
        let access: (URL) -> Void = { root in
            result = Result { try self.perform(request, body: body, root: root) }
        }
        let coordinator = NSFileCoordinator()
        if writing {
            coordinator.coordinate(writingItemAt: url, options: [], error: &error, byAccessor: access)
        } else {
            coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error, byAccessor: access)
        }
        if let error { throw ShareError(error.localizedDescription, .io) }
        guard let result else { throw ShareError("Could not access the share.", .io) }
        return try result.get()
    }

    // Walk relative to the opened grant. Never follow a symlink, even if a
    // directory is replaced between requests. Only patch existing bytes.
    private func perform(_ request: FileRequest, body: Data, root: URL) throws -> (FileReply, Data) {
        let parts = request.path.isEmpty ? [] : request.path.components(separatedBy: "/")
        guard request.path.utf8.count <= 4096,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) })
        else { throw ShareError("Invalid relative path.", .invalid) }
        let flags = O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let mode = request.op == .write ? O_RDWR : O_RDONLY
        var fd = open(root.path, flags | (parts.isEmpty ? mode : O_RDONLY | O_DIRECTORY))
        guard fd >= 0 else { throw failure() }
        defer { close(fd) }
        for (i, part) in parts.enumerated() {
            let child = openat(fd, part, flags | (i == parts.count - 1 ? mode : O_RDONLY | O_DIRECTORY))
            guard child >= 0 else { throw failure() }
            close(fd)
            fd = child
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw failure() }
        let directory = info.st_mode & S_IFMT == S_IFDIR
        guard directory || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1)
        else { throw ShareError("Only folders and regular files without hard links are supported.", .denied) }
        func version() -> String {
            "\(info.st_dev)-\(info.st_ino)-\(info.st_size)-\(info.st_ctimespec.tv_sec)-\(info.st_ctimespec.tv_nsec)"
        }
        var reply = FileReply(name: parts.last ?? root.lastPathComponent, directory: directory,
                              size: info.st_size, version: version(), writable: writable)
        if let expected = request.version, expected != reply.version {
            throw ShareError("File changed. Read it again before continuing.", .changed)
        }
        let offset = request.offset ?? 0
        guard offset >= 0 else { throw ShareError("Negative offset.", .invalid) }
        switch request.op {
        case .stat:
            reply.protocol = FileLink.protocolVersion
        case .list:
            guard directory else { throw ShareError("Expected a folder.", .invalid) }
            let copy = dup(fd)
            guard copy >= 0 else { throw failure() }
            guard let dir = fdopendir(copy) else { close(copy); throw failure() }
            defer { closedir(dir) }
            var entries = [String]()
            var index: Int64 = 0
            while true {
                errno = 0
                guard let item = readdir(dir) else {
                    if errno != 0 { throw failure() }
                    break
                }
                let name = withUnsafeBytes(of: item.pointee.d_name) {
                    String(decoding: $0.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
                }
                if name == "." || name == ".." { continue }
                if index >= offset {
                    if entries.count == 128 { reply.next = index; break }
                    entries.append(name + (item.pointee.d_type == DT_DIR ? "/" : ""))
                }
                index += 1
            }
            reply.entries = entries
        case .read:
            // A range may end in one or two hops of [width, base, scale]: read a
            // little-endian integer of that width at the offset and go on from
            // base + value * scale. The bytes sent are each pointer, then the
            // `count` bytes where the last one leads.
            let ranges = request.ranges ?? []
            func hops(_ range: [Int64]) -> [(width: Int, base: Int64, scale: Int64)] {
                stride(from: 2, to: range.count, by: 3).map { (Int(range[$0]), range[$0 + 1], range[$0 + 2]) }
            }
            func bytes(_ range: [Int64]) -> Int { Int(range[1]) + hops(range).reduce(0) { $0 + $1.width } }
            guard !directory, (1...FileLink.maxRanges).contains(ranges.count),
                  ranges.allSatisfy({ range in
                      [2, 5, 8].contains(range.count) && (1...Int64(FileLink.maxRead)).contains(range[1])
                          && (0...Int64.max - range[1]).contains(range[0])
                          && hops(range).allSatisfy { ($0.width == 4 || $0.width == 8) && $0.base >= 0 && $0.scale >= 0 }
                  }),
                  ranges.reduce(0, { $0 + bytes($1) }) <= FileLink.maxRead
            else { throw ShareError("Read 1–\(FileLink.maxRanges) ranges of [offset, count] or [offset, count, width, base, scale, …], \(FileLink.maxRead) bytes in all, from a regular file.", .invalid) }
            var data = Data(count: ranges.reduce(0, { $0 + bytes($1) }))
            var counts = [Int]()
            var filled = 0
            try data.withUnsafeMutableBytes { buffer in
                func fill(_ wanted: Int, at offset: Int64) throws -> Int {
                    var done = 0
                    while done < wanted {
                        let n = pread(fd, buffer.baseAddress! + filled + done, wanted - done, offset + Int64(done))
                        if n < 0, errno == EINTR { continue }
                        guard n >= 0 else { throw failure() }
                        if n == 0 { break }
                        done += n
                    }
                    filled += done
                    return done
                }
                for (index, range) in ranges.enumerated() {
                    var offset = range[0]
                    var done = 0
                    for hop in hops(range) {
                        let lost = ShareError("Range \(index): a pointer lies or leads outside the file.", .invalid)
                        guard offset <= info.st_size - Int64(hop.width), try fill(hop.width, at: offset) == hop.width else { throw lost }
                        done += hop.width
                        let value = (1...hop.width).reduce(UInt64(0)) { $0 << 8 | UInt64(buffer[filled - $1]) }
                        let (product, tooBig) = value.multipliedReportingOverflow(by: UInt64(hop.scale))
                        let (target, pastEnd) = product.addingReportingOverflow(UInt64(hop.base))
                        guard !tooBig, !pastEnd, target < UInt64(info.st_size) else { throw lost }
                        offset = Int64(target)
                    }
                    counts.append(done + (try fill(Int(range[1]), at: offset)))
                }
            }
            reply.counts = counts
            return (reply, data.prefix(filled))
        case .write:
            guard !directory, request.version != nil, request.count == body.count,
                  (1...FileLink.maxWrite).contains(body.count), offset <= info.st_size - Int64(body.count)
            else { throw ShareError("Supply a version and overwrite 1–\(FileLink.maxWrite) existing bytes.", .invalid) }
            let n = body.withUnsafeBytes { pwrite(fd, $0.baseAddress, body.count, offset) }
            guard n >= 0 else { throw failure() }
            guard n == body.count else { throw ShareError("Partial write. Check the file.", .io) }
            guard fstat(fd, &info) == 0 else { throw failure() }
            reply.version = version()
        case .ping, .link:
            throw ShareError("Not a file operation.", .invalid)
        }
        return (reply, Data())
    }

    private func failure() -> ShareError {
        let code = errno
        let kind: ShareError.Code = switch code {
        case ENOENT, ENOTDIR: .notFound
        case ELOOP, EACCES, EPERM: .denied
        default: .io
        }
        return ShareError(String(cString: strerror(code)), kind)
    }
}
