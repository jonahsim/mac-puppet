#!/usr/bin/env python3
"""Range access to the item shared in Mac Puppet. Paths are relative to the grant."""
import argparse
import io
import json
import random
import socket
import statistics
import struct
import sys
import time
from pathlib import Path

SOCKET = Path.home() / "Library/Application Support/Mac Puppet Helper/files/control.sock"
REQUEST, REPLY, DATA, CANCEL, BODY = 27, 28, 29, 30, 31
MAX_FRAME = 1 << 20
MAX_RANGES = 1024
MAX_READ = 4 << 20
MAX_WRITE = 262144
BLOCK = 1 << 20


class PuppetError(OSError):
    """`code` is one of busy, disconnected, changed, not_shared, not_found,
    read_only, denied, invalid, io, protocol, or timeout (this side waited)."""
    def __init__(self, message, code=None, id=None):
        super().__init__(message)
        self.code = code
        self.id = id


class Link:
    """One persistent connection to the helper, carrying any number of
    requests at once. `timeout` is how long to wait with nothing arriving."""
    def __init__(self, path=None, timeout=60):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(timeout)
        try:
            self.sock.connect(str(path or SOCKET))
        except (FileNotFoundError, ConnectionRefusedError):
            self.sock.close()
            raise PuppetError("Mac Puppet Helper isn't running.", "disconnected") from None
        self.next_id = 0
        self.heard = False
        self.pending = {}   # id -> None until the reply, then [reply, chunks, remaining]
        self.finished = {}  # id -> (reply, data), in the order they finished

    def close(self):
        self.sock.close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def _frame(self, kind, id, body=b""):
        return struct.pack(">IBI", len(body) + 5, kind, id) + body

    def send(self, op, path="", body=None, **params):
        """Sends a request without waiting. Returns its id."""
        self.next_id = (self.next_id + 1) & 0xFFFFFFFF
        id = self.next_id
        message = dict(op=op, path=path, **{k: v for k, v in params.items() if v is not None})
        if body is not None:
            message["count"] = len(body)
        out = [self._frame(REQUEST, id, json.dumps(message).encode())]
        if body:
            view = memoryview(body)
            out += [self._frame(BODY, id, bytes(view[i:i + 65536])) for i in range(0, len(body), 65536)]
        self.sock.sendall(b"".join(out))
        self.pending[id] = None
        return id

    def cancel(self, id):
        if self.pending.pop(id, False) is not False:
            self.sock.sendall(self._frame(CANCEL, id))
        self.finished.pop(id, None)

    def _exactly(self, count):
        data = bytearray()
        while len(data) < count:
            try:
                chunk = self.sock.recv(min(count - len(data), 1 << 20))
            except socket.timeout:
                raise PuppetError("No reply from Mac Puppet Helper. Verify any pending write.", "timeout") from None
            if not chunk:
                if self.heard:
                    raise PuppetError("Mac Puppet Helper closed the connection. Verify any pending write.",
                                      "disconnected")
                raise PuppetError("Mac Puppet Helper closed the connection without replying: "
                                  "it may be too old for file protocol 2. Update it.", "protocol")
            data += chunk
        return bytes(data)

    def _pump(self):
        length, kind, id = struct.unpack(">IBI", self._exactly(9))
        if not 5 <= length <= MAX_FRAME:
            raise PuppetError("Malformed frame from the helper.", "protocol")
        body = self._exactly(length - 5)
        self.heard = True
        entry = self.pending.get(id)
        if id not in self.pending:
            return
        if kind == REPLY:
            reply = json.loads(body)
            remaining = 0 if "error" in reply else sum(reply.get("counts") or [])
            entry = self.pending[id] = [reply, [], remaining]
        elif kind == DATA and entry is not None:
            entry[1].append(body)
            entry[2] -= len(body)
            if entry[2] < 0:
                raise PuppetError("More data than announced.", "protocol")
        else:
            raise PuppetError("Unexpected frame from the helper.", "protocol")
        if entry[2] == 0:
            del self.pending[id]
            self.finished[id] = (entry[0], b"".join(entry[1]))

    def receive(self, id=None):
        """Returns (id, reply, data) for the next request to finish, or for
        `id`. Raises PuppetError if that request failed."""
        while True:
            if id is None and self.finished:
                id = next(iter(self.finished))
            if id is not None and id in self.finished:
                reply, data = self.finished.pop(id)
                if "error" in reply:
                    raise PuppetError(reply["error"], reply.get("code"), id)
                return id, reply, data
            if id is None and not self.pending or id is not None and id not in self.pending:
                raise PuppetError("No such request pending.", "invalid")
            self._pump()

    def request(self, op, path="", body=None, **params):
        """One request, waited for: (reply, data)."""
        _, reply, data = self.receive(self.send(op, path, body, **params))
        return reply, data

    def read(self, path, ranges, version=None):
        """Bytes for each [offset, count], short only at the end of the file.
        Splits into as many pipelined requests as the limits need."""
        pieces, batches, batch, size = [], [], [], 0
        for index, (offset, count) in enumerate(ranges):
            while count > 0:
                part = min(count, MAX_READ)
                if len(batch) == MAX_RANGES or size + part > MAX_READ:
                    batches.append(batch)
                    batch, size = [], 0
                batch.append((index, offset, part))
                size += part
                offset += part
                count -= part
        if batch:
            batches.append(batch)
        ids = [self.send("read", path, ranges=[[o, c] for _, o, c in b], version=version) for b in batches]
        result = [bytearray() for _ in ranges]
        try:
            for id, batch in zip(ids, batches):
                reply, data = self.receive(id)[1:]
                position = 0
                for (index, _, _), count in zip(batch, reply["counts"]):
                    result[index] += data[position:position + count]
                    position += count
        except BaseException:
            for id in ids:
                self.cancel(id)
            raise
        return [bytes(r) for r in result]


_shared = None


def link():
    global _shared
    if _shared is None:
        _shared = Link()
    return _shared


def request(op, path="", body=None, **params):
    """The reply to one request on the shared link."""
    return link().request(op, path, body, **params)[0]


class PhoneFile(io.RawIOBase):
    """Seekable, version-checked binary file. Use with io.BufferedReader or zipfile."""
    def __init__(self, path="", mode="rb"):
        if mode not in ("rb", "r+b"):
            raise ValueError("Use rb or r+b")
        info = request("stat", path)
        if info["directory"]:
            raise IsADirectoryError(path)
        self.path = path
        self.size = info["size"]
        self.version = info["version"]
        self.pos = 0
        self.edit = mode == "r+b"
        if self.edit and not info["writable"]:
            raise PermissionError("Enable Allow Mac edits first")

    def readable(self):
        return True

    def seekable(self):
        return True

    def writable(self):
        return self.edit

    def tell(self):
        self._checkClosed()
        return self.pos

    def seek(self, offset, whence=0):
        self._checkClosed()
        if whence not in (0, 1, 2):
            raise ValueError("Invalid whence")
        pos = (0, self.pos, self.size)[whence] + offset
        if pos < 0:
            raise ValueError("Negative position")
        self.pos = pos
        return pos

    def readinto(self, buffer):
        self._checkClosed()
        count = min(len(buffer), BLOCK, self.size - self.pos)
        if count <= 0:
            return 0
        data = link().read(self.path, [[self.pos, count]], self.version)[0]
        if len(data) != count:
            raise OSError("Short read")
        buffer[:count] = data
        self.pos += count
        return count

    def write(self, data):
        self._checkClosed()
        if not self.edit:
            raise io.UnsupportedOperation("Read-only")
        if not 0 < len(data) <= min(MAX_WRITE, self.size - self.pos):
            raise ValueError("Overwrite 1–262144 existing bytes")
        reply = request("write", self.path, body=bytes(data), offset=self.pos, version=self.version)
        self.version = reply["version"]
        self.pos += len(data)
        return len(data)


def bench(path):
    out = Link()
    info = out.request("link")[0]
    rtt = info.get("rtt")
    print(f"route {info.get('route')}, rtt {rtt * 1000:.0f} ms" if rtt else f"route {info.get('route')}, rtt unknown")
    stat = out.request("stat", path)[0]
    if stat["directory"]:
        raise PuppetError("Bench needs a file.", "invalid")
    size, version = stat["size"], stat["version"]
    pages = max(1, size // 4096)

    def ranges(n, count=4096):
        return [[random.randrange(pages) * 4096, count] for _ in range(n)]

    def timed(action):
        start = time.monotonic()
        action()
        return time.monotonic() - start

    times = [timed(lambda: out.read(path, ranges(1), version)) for _ in range(10)]
    print(f"4 KiB read, sequential x10: median {statistics.median(times) * 1000:.0f} ms")
    print(f"64 x 4 KiB ranges in one request: {timed(lambda: out.read(path, ranges(64), version)) * 1000:.0f} ms")

    def pipelined():
        ids = [out.send("read", path, ranges=ranges(1), version=version) for _ in range(16)]
        for id in ids:
            out.receive(id)
    print(f"16 x 4 KiB pipelined: {timed(pipelined) * 1000:.0f} ms")
    for count in (1 << 20, 4 << 20):
        count = min(count, size)
        start = random.randrange(max(1, size - count + 1)) // 4096 * 4096
        seconds = timed(lambda: out.read(path, [[start, count]], version))
        print(f"{count >> 10} KiB read: {seconds:.2f} s, {count / 1024 / seconds:.0f} KiB/s")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("stat", "ls", "read", "write", "link", "bench"):
        command = commands.add_parser(name)
        if name == "link":
            continue
        if name in ("read", "write"):
            command.add_argument("offset", type=int)
        if name == "read":
            command.add_argument("count", type=int)
        if name == "write":
            command.add_argument("version", help="Version from stat. Reads replacement bytes from stdin.")
        command.add_argument("path", nargs="?", default="", help="Relative file or folder (default: shared item)")
    args = parser.parse_args()
    if args.command == "ls":
        offset, version = 0, None
        while offset is not None:
            page = request("list", args.path, offset=offset, version=version)
            for entry in page["entries"]:
                print(json.dumps(entry, ensure_ascii=False))
            offset, version = page.get("next"), page["version"]
    elif args.command in ("stat", "link"):
        print(json.dumps(request(args.command, getattr(args, "path", "")), ensure_ascii=False, indent=2))
    elif args.command == "write":
        data = sys.stdin.buffer.read(MAX_WRITE + 1)
        if not 1 <= len(data) <= MAX_WRITE:
            parser.error("Supply 1–262144 bytes on stdin")
        print(json.dumps(request("write", args.path, body=data, offset=args.offset, version=args.version)))
    elif args.command == "read":
        if args.offset < 0 or args.count < 0:
            parser.error("Offset and count can't be negative")
        offset, end = args.offset, args.offset + args.count
        version = request("stat", args.path)["version"]
        while offset < end:
            count = min(end - offset, 16 * MAX_READ)
            data = link().read(args.path, [[offset, count]], version)[0]
            sys.stdout.buffer.write(data)
            if len(data) < count:
                break
            offset += count
    else:
        bench(args.path)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, struct.error) as error:
        sys.exit(f"Mac Puppet: {error}")
