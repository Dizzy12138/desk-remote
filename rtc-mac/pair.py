"""Ephemeral lab signaling over a loopback-only SSH forward. No media forwarding."""
import argparse
import hashlib
import hmac
import os
import secrets
import socket
import subprocess
import threading
import time
import sys
from pathlib import Path

PORT = int(os.environ.get("DESK_LAB_PORT", "29877"))


def connect(listen):
    if listen:
        with socket.create_server(("127.0.0.1", PORT)) as server:
            server.settimeout(90)
            return server.accept()[0]
    # SSH accepts a forwarded TCP connection even between two Air listeners.
    # Only retry an empty transport. Invalid challenges still fail immediately.
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        sock = None
        try:
            sock = socket.create_connection(("127.0.0.1", PORT), timeout=3)
            sock.settimeout(8)
            if sock.recv(1, socket.MSG_PEEK):
                return sock
        except (ConnectionRefusedError, ConnectionResetError):
            pass
        except Exception:
            if sock is not None:
                sock.close()
            raise
        if sock is not None:
            sock.close()
        time.sleep(.1)
    raise TimeoutError("no signal listener")


def bounded_line(reader):
    data = reader.readline(66000)
    if data and not data.endswith(b"\n"):
        raise ValueError("invalid frame")
    return data


def mac(key, payload):
    return hmac.new(key, payload, hashlib.sha256).hexdigest().encode()


def authenticate(sock, reader, key, host):
    nonce = secrets.token_hex(32).encode()
    sock.sendall(nonce + b"\n")
    other = bounded_line(reader).rstrip()
    if len(other) != 64:
        raise ValueError("invalid nonce")
    context = nonce + other if host else other + nonce
    tx, rx = (mac(key, context + side) for side in [b"host", b"view"])
    if not host:
        tx, rx = rx, tx
    sock.sendall(mac(tx, b"proof") + b"\n")
    if not hmac.compare_digest(bounded_line(reader), mac(rx, b"proof") + b"\n"):
        raise ValueError("peer authentication failed")
    return tx, rx


def bridge(sock, reader, tx, rx, proc, seconds):
    def outbound():
        try:
            for i, data in enumerate(iter(lambda: bounded_line(proc.stdout), b"")):
                tag = mac(tx, i.to_bytes(8, "big") + data)
                sock.sendall(tag + data)
        finally:
            sock.shutdown(socket.SHUT_WR)

    thread = threading.Thread(target=outbound, daemon=True)
    thread.start()
    sock.settimeout(seconds + 10)
    try:
        for i, data in enumerate(iter(lambda: bounded_line(reader), b"")):
            tag = mac(rx, i.to_bytes(8, "big") + data[64:])
            if not hmac.compare_digest(tag, data[:64]):
                raise ValueError("invalid signal")
            proc.stdin.write(data[64:])
            proc.stdin.flush()
    finally:
        proc.stdin.close()
        thread.join(4)


def metrics(proc, start):
    for line in proc.stderr:
        if line.startswith(b"first_present_ms="):
            print("signal_to_present_observed_ms=%.1f" % (1000 * (time.monotonic() - start)), flush=True)
        sys.stderr.buffer.write(line)
        sys.stderr.buffer.flush()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("role", choices=["host", "test-host", "window", "view"])
    parser.add_argument("--listen", action="store_true")
    parser.add_argument("--seconds", type=int, default=65)
    parser.add_argument("--binary", default=".build/release/DeskRTC")
    parser.add_argument("--key", type=Path, required=True)
    args = parser.parse_args()
    if args.key.stat().st_mode & 0o077 or args.key.stat().st_uid != os.getuid():
        parser.error("private key file required")
    key = args.key.read_bytes()
    if len(key) != 32:
        parser.error("expected 32 random bytes")
    requested = time.monotonic()
    with connect(args.listen) as sock, sock.makefile("rb") as reader:
        sock.settimeout(8)
        start = time.monotonic() if args.listen else requested
        tx, rx = authenticate(sock, reader, key, args.role != "view")
        with subprocess.Popen([args.binary, args.role, str(args.seconds)],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            logger = threading.Thread(target=metrics, args=(proc, start), daemon=True)
            logger.start()
            print("signal_and_spawn_ms=%.1f" % (1000 * (time.monotonic() - start)), flush=True)
            try:
                bridge(sock, reader, tx, rx, proc, args.seconds)
                result = proc.wait(timeout=5)
                logger.join(2)
                return result
            finally:
                if proc.poll() is None:
                    proc.terminate()


if __name__ == "__main__":
    raise SystemExit(main())
