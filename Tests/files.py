import os
from pathlib import Path
import random
import socket
import struct
import subprocess
import sys
import tempfile
import time

import puppet_files as files


def fails(code, action):
    try:
        action()
    except files.PuppetError as error:
        assert error.code == code, (code, error.code, error)
    else:
        raise AssertionError(f"expected {code}")


with tempfile.TemporaryDirectory(dir="/private/tmp") as temp:
    folder = Path(temp)
    root = folder / "share"
    root.mkdir()
    (folder / "outside").write_bytes(b"secret")
    (root / "link").symlink_to(folder / "outside")
    (root / "dirlink").symlink_to(folder)
    os.link(folder / "outside", root / "hard")
    (root / "nested").mkdir()
    (root / "nested/한글").write_bytes(b"ok")
    (root / "random").write_bytes(random.randbytes(6 << 20))
    with (root / "big").open("wb") as f:
        f.truncate(127_000_000_000)
    files.SOCKET = folder / "bridge/control.sock"
    proc = subprocess.Popen([sys.argv[1], temp])
    try:
        for _ in range(300):
            if proc.poll() is not None:
                raise RuntimeError("Harness failed")
            if files.SOCKET.exists():
                break
            time.sleep(.1)
        else:
            raise RuntimeError("No socket")

        # Grants, as before.
        assert "nested/" in files.request("list")["entries"]
        with files.PhoneFile("nested/한글") as f:
            assert f.read(2) == b"ok"
        with files.PhoneFile("big", "r+b") as f:
            version = f.version
            f.seek(-4, 2)
            assert f.write(b"test") == 4
            f.seek(-files.BLOCK, 2)
            assert f.read(files.BLOCK) == bytes(files.BLOCK - 4) + b"test"
            assert f.read(1) == b""
            fails("changed", lambda: files.request("write", "big", body=b"a", version=version, offset=0))
        info = files.request("stat", "big")
        assert info["protocol"] == 2 and info["size"] == 127_000_000_000
        fails("not_found", lambda: files.request("stat", "missing"))
        fails("denied", lambda: files.request("stat", "link"))
        fails("denied", lambda: files.request("stat", "hard"))
        fails("invalid", lambda: files.request("stat", "../outside"))
        fails("invalid", lambda: files.request("read", "big", ranges=[]))
        fails("invalid", lambda: files.request("read", "big", ranges=[[0, 1]] * 1025))
        fails("invalid", lambda: files.request("read", "big", ranges=[[0, (4 << 20) + 1]]))
        fails("invalid", lambda: files.request("rename", "big"))
        fails("invalid", lambda: files.request("link", "big", ranges="nonsense"))
        print("Passed grant checks, TLS bridge, PhoneFile, stale writes, error codes and 127 GB sparse file")

        # Link state.
        for _ in range(50):
            state = files.request("link")
            if state.get("rtt") is not None:
                break
            time.sleep(.1)
        assert state["protocol"] == 2 and state["connected"] and state["route"] == "loopback", state
        assert 0 < state["rtt"] < 1 and state["limits"] == {"ranges": 1024, "bytes": 4 << 20, "inFlight": 16, "hops": 2}

        # Exact bytes, many ranges, both directions of raw bytes. Read the
        # file now: the harness wrote into it.
        data = (root / "random").read_bytes()
        size = len(data)
        link = files.link()
        version = files.request("stat", "random")["version"]
        ranges = [[random.randrange(size), random.randrange(1, 9000)] for _ in range(200)]
        ranges += [[size - 10, 10], [size - 3, 50], [size, 7], [size + 100, 1]]
        for (offset, count), got in zip(ranges, link.read("random", ranges, version)):
            assert got == data[offset:offset + count]
        # Pointers followed on the far side: a u64 at 800 leading to 5000, and a
        # u32 at 900 holding entry 7 of a table of u64s at 1000, which leads to 6000.
        with (root / "random").open("r+b") as f:
            f.seek(800); f.write((5000).to_bytes(8, "little"))
            f.seek(900); f.write((7).to_bytes(4, "little"))
            f.seek(1000 + 8 * 7); f.write((6000).to_bytes(8, "little"))
            f.seek(700); f.write((size * 2).to_bytes(8, "little"))
            f.seek(size - 8); f.write((size - 3).to_bytes(8, "little"))
        data = (root / "random").read_bytes()
        version = files.request("stat", "random")["version"]
        reply, got = link.request("read", "random", ranges=[[800, 512, 8, 0, 1], [10, 20], [900, 100, 4, 1000, 8, 8, 0, 1],
                                                            [size - 8, 50, 8, 0, 1]])
        assert reply["counts"] == [520, 20, 112, 11], reply
        assert got == (data[800:808] + data[5000:5512] + data[10:30] + data[900:904] + data[1056:1064] + data[6000:6100]
                       + data[size - 8:] + data[size - 3:])
        for bad in ([700, 16, 8, 0, 1], [size - 4, 16, 8, 0, 1], [800, 16, 8, 1 << 62, 1 << 62], [800, 16, 2, 0, 1],
                    [800, 16, 8, 0], [800, 16, 8, 0, 1, 8, 0, 1, 8, 0, 1], [800, 16, 8, -1, 1]):
            fails("invalid", lambda: link.request("read", "random", ranges=[[0, 4], bad]))
        reply, got = link.request("read", "random", ranges=[[1, 4 << 20]])
        assert reply["counts"] == [4 << 20] and got == data[1:1 + (4 << 20)]
        ranges = [[random.randrange(size), 4096] for _ in range(3000)] + [[0, size]]
        for (offset, count), got in zip(ranges, link.read("random", ranges)):
            assert got == data[offset:offset + count]
        patch = bytes(range(256)) * 800
        reply = files.request("write", "random", body=patch, version=version, offset=12345)
        assert reply["version"] != version
        assert link.read("random", [[12345, len(patch)]])[0] == patch
        data = (root / "random").read_bytes()
        assert data[12345:12345 + len(patch)] == patch
        fails("changed", lambda: link.read("random", [[0, 1]], version))
        print("Passed multi-range reads, followed pointers, 4 MiB replies, split reads and raw writes in body frames")

        # Pipelining on one socket, and two sockets at once.
        expected = {}
        for _ in range(100):
            offset = random.randrange(size)
            expected[link.send("read", "random", ranges=[[offset, 1000], [offset // 2, 3]])] = offset
        while expected:
            id, reply, got = link.receive()
            offset = expected.pop(id)
            assert got == data[offset:offset + 1000] + data[offset // 2:offset // 2 + 3]
        with files.Link(files.SOCKET) as a, files.Link(files.SOCKET) as b:
            jobs = []
            for i in range(40):
                side = (a, b)[i % 2]
                offset = random.randrange(size)
                jobs.append((side, side.send("read", "random", ranges=[[offset, 65536]]), offset))
            for side, id, offset in reversed(jobs):
                assert side.receive(id)[2] == data[offset:offset + 65536]
        print("Passed 100 pipelined requests and two sockets at once")

        # A caller that leaves frees the link at once.
        gone = files.Link(files.SOCKET)
        for i in range(16):
            gone.send("read", "big", ranges=[[i << 22, 4 << 20]])
        gone.close()
        start = time.monotonic()
        with files.Link(files.SOCKET) as fresh:
            assert fresh.request("stat", "random")[0]["size"] == size
        assert time.monotonic() - start < 2

        # A malformed frame closes only that client.
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as bad:
            bad.settimeout(5)
            bad.connect(str(files.SOCKET))
            bad.sendall(struct.pack(">IBI", 5, 99, 1))
            assert bad.recv(1) == b""
        assert files.request("stat")["directory"]
        print("Passed prompt release after a caller leaves and malformed frames")
        assert proc.poll() is None, "Harness exited"
    finally:
        proc.terminate()
        proc.wait()
