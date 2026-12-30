#!/usr/bin/env python3
"""Runs DeskRTC while a virtual network card owns the routing table, as proxies in TUN mode set it up.

sudo python3 mac-tunnel.py <DeskRTC> [older DeskRTC that must fail]
Everything sent into the tunnel is counted and dropped. The media process must still learn its public address, which
is only possible through the real network card. For test machines: traffic of the whole Mac stops for some seconds.
"""
import fcntl
import os
import re
import select
import socket
import struct
import subprocess
import sys
import threading
import time

IP_BOUND_IF = 25
STUN = [("stun.cloudflare.com", 3478), ("stun.l.google.com", 19302)]


def ask(server, source, index=None):
    """One STUN question from a socket bound to `source`, optionally held to a network card."""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.bind((source, 0))
        if index:
            s.setsockopt(socket.IPPROTO_IP, IP_BOUND_IF, index)
        s.settimeout(1)
        for _ in range(3):
            try:
                s.sendto(struct.pack("!HHI", 1, 0, 0x2112A442) + os.urandom(12), server)
                return s.recv(512)[:2] == b"\x01\x01"
            except OSError:
                continue
    return False


class Tunnel:
    def __enter__(self):
        self.fd = socket.socket(socket.PF_SYSTEM, socket.SOCK_DGRAM, 2)
        info = fcntl.ioctl(self.fd, 0xC0644E03, struct.pack("<I96s", 0, b"com.apple.net.utun_control"))
        self.fd.connect((struct.unpack("<I", info[:4])[0], 0))
        self.name = self.fd.getsockopt(2, 2, 32).rstrip(b"\0").decode()
        subprocess.run(["ifconfig", self.name, "198.18.0.1", "198.18.0.1", "up"], check=True)
        self.swallowed, self.open = 0, True
        threading.Thread(target=self.drain, daemon=True).start()
        for net in ("0.0.0.0/1", "128.0.0.0/1"):
            subprocess.run(["route", "-qn", "add", "-net", net, "-interface", self.name], check=True)
        return self

    def drain(self):
        while self.open:
            if select.select([self.fd], [], [], 0.2)[0] and self.open:
                packet = self.fd.recv(65535)
                self.swallowed += len(packet) > 32 and packet[13] == 17

    def __exit__(self, *_):
        for net in ("0.0.0.0/1", "128.0.0.0/1"):
            subprocess.run(["route", "-qn", "delete", "-net", net, "-interface", self.name], check=False)
        self.open = False
        time.sleep(0.4)
        self.fd.close()


def gather(program, servers):
    env = {"HOME": os.environ["HOME"], "PATH": "/usr/bin:/bin",
           "DESK_STUN": ",".join(f"stun:{ip}:{port}" for ip, port in servers)}
    process = subprocess.Popen([program, "test-host", "8"], env=env, stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    # Closing the input would end the process early.
    out, err = [], []
    readers = [threading.Thread(target=lambda p, to: to.extend(p), args=a)
               for a in ((process.stdout, out), (process.stderr, err))]
    [r.start() for r in readers]
    process.wait(timeout=40)
    [r.join() for r in readers]
    found = len(re.findall(r"typ srflx", "".join(out)))
    path = [line.strip() for line in err if line.startswith(("path ", "egress"))]
    return found, path[-1] if path else "no path report"


def main():
    program, older = sys.argv[1], sys.argv[2:]
    servers = [(socket.gethostbyname(name), port) for name, port in STUN]
    route = subprocess.run(["route", "-n", "get", "default"], capture_output=True, text=True, check=True).stdout
    card = re.search(r"interface: (\S+)", route)[1]
    source = subprocess.run(["ipconfig", "getifaddr", card], capture_output=True, text=True, check=True).stdout.strip()
    index = socket.if_nametoindex(card)
    servers = [s for s in servers if ask(s, source)]
    if not servers:
        sys.exit("no STUN server answers from this Mac even without a tunnel")
    print(f"without tunnel: {gather(program, servers)}", flush=True)
    results = {}
    with Tunnel() as tunnel:
        results["plain socket"] = any(ask(s, source) for s in servers)
        results["held socket"] = any(ask(s, source, index) for s in servers)
        for key, path in [("current", program)] + [("older", p) for p in older]:
            before = tunnel.swallowed
            found, report = gather(path, servers)
            results[key] = found > 0
            print(f"tunnel, {key}: public addresses={found} dropped in tunnel={tunnel.swallowed - before} {report}",
                  flush=True)
    print(results)
    if results["plain socket"]:
        sys.exit("the tunnel did not take over the traffic, so this proves nothing")
    if not (results["held socket"] and results["current"]) or results.get("older"):
        sys.exit("direct media does not get past the tunnel")
    print("direct media past a proxy's virtual network card: passed")


main()
