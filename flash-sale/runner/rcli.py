#!/usr/bin/env python3
"""A tiny Redis client (RESP over a socket), so the runner needs no redis-cli package.

    rcli.py HOST PING
    rcli.py HOST HSET shop:flags localCache false
    rcli.py HOST --seed-recent 3000          # fill recent:1 with N fake purchases
    rcli.py HOST --hotkeys 10                # top keys by LFU frequency (needs allkeys-lfu)
"""
import socket
import sys


class Redis:
    def __init__(self, host, port=6379, timeout=5.0):
        self.s = socket.create_connection((host, port), timeout=timeout)
        self.f = self.s.makefile("rb")

    def send(self, *args):
        out = [f"*{len(args)}\r\n".encode()]
        for a in args:
            b = a if isinstance(a, bytes) else str(a).encode()
            out.append(b"$%d\r\n%s\r\n" % (len(b), b))
        self.s.sendall(b"".join(out))

    def read(self):
        line = self.f.readline()
        if not line:
            raise ConnectionError("redis closed the connection")
        t, rest = line[:1], line[1:-2]
        if t == b"+":
            return rest.decode()
        if t == b"-":
            return RuntimeError(rest.decode())
        if t == b":":
            return int(rest)
        if t == b"$":
            n = int(rest)
            if n < 0:
                return None
            data = self.f.read(n + 2)[:-2]
            return data.decode(errors="replace")
        if t == b"*":
            n = int(rest)
            return None if n < 0 else [self.read() for _ in range(n)]
        raise ValueError(f"bad reply {line!r}")

    def cmd(self, *args):
        self.send(*args)
        return self.read()

    def pipeline(self, commands):
        for c in commands:
            self.send(*c)
        return [self.read() for _ in commands]


def info(r, section=""):
    raw = r.cmd("INFO", section) if section else r.cmd("INFO")
    out = {}
    for line in raw.splitlines():
        if ":" in line and not line.startswith("#"):
            k, v = line.split(":", 1)
            out[k] = v
    return out


def seed_recent(r, n):
    r.cmd("DEL", "recent:1")
    batch = []
    for i in range(n):
        batch.append(("LPUSH", "recent:1", f"c{10000 + i} bought 1 at 1797000000000"))
        if len(batch) == 500:
            r.pipeline(batch)
            batch = []
    if batch:
        r.pipeline(batch)
    return r.cmd("LLEN", "recent:1")


def hotkeys(r, top):
    freq = []
    cursor = "0"
    while True:
        cursor, keys = r.cmd("SCAN", cursor, "COUNT", 1000)
        if keys:
            res = r.pipeline([("OBJECT", "FREQ", k) for k in keys])
            freq += [(f, k) for k, f in zip(keys, res) if isinstance(f, int)]
        if cursor == "0":
            break
    freq.sort(reverse=True)
    return freq[:top]


def main():
    host = sys.argv[1]
    args = sys.argv[2:]
    r = Redis(host)
    if args[0] == "--seed-recent":
        print(seed_recent(r, int(args[1])))
    elif args[0] == "--hotkeys":
        for f, k in hotkeys(r, int(args[1])):
            mem = r.cmd("MEMORY", "USAGE", k)
            print(f"{f:>4}  {k}  ({mem} bytes)")
    else:
        res = r.cmd(*args)
        if isinstance(res, list):
            print("\n".join(str(x) for x in res))
        else:
            print(res)
            if isinstance(res, RuntimeError):
                sys.exit(1)


if __name__ == "__main__":
    main()
