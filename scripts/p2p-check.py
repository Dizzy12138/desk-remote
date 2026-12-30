#!/usr/bin/env python3
"""检查两台电脑之间的 UDP 能否直接互通，不经过 Desk Remote 客户端。不改任何设置，不需要管理员权限。

1. 两台都运行  python3 p2p-check.py
2. 每台会显示“本机地址”。把它写进对方电脑的 ~/desk-peer.txt（十分钟内完成即可，先后不限）
3. 两边会自动互发约 20 秒，然后显示结果

本机地址含公网 IP，只在自己的两台电脑之间传递。结果里不含地址。
"""
import os
import re
import socket
import struct
import subprocess
import sys
import time

COOKIE = 0x2112A442
STUN = [("183.195.251.174", 44206), ("162.159.207.0", 3478), ("74.125.250.129", 19302)]
PEER = os.path.expanduser("~/desk-peer.txt")
WAIT, SEND = 600, 20


def card():
    """The real network card behind the default route, or the first one with an address."""
    text = subprocess.run(["ifconfig"], capture_output=True, text=True, check=True).stdout
    found = {}
    for block in re.split(r"\n(?=\S)", text):
        name, flags = block.split(":")[0], block.split("\n")[0]
        ips = [ip for ip in re.findall(r"\binet (?:addr:)?(\d+\.\d+\.\d+\.\d+)", block) if not ip.startswith("169.254.")]
        if ips and "LOOPBACK" not in flags and "POINTOPOINT" not in flags and not name.startswith(("bridge", "docker")):
            found[name] = ips[0]
    route = subprocess.run(["route", "-n", "get", "default"], capture_output=True, text=True).stdout
    name = re.search(r"interface: (\S+)", route)
    name = name[1] if name and name[1] in found else next(iter(found), None)
    if not name:
        sys.exit("没有找到可用的网卡")
    return name, found[name]


def question():
    return struct.pack("!HHI", 1, 0, COOKIE) + os.urandom(12)


def mapped(data):
    if len(data) < 20 or data[:2] != b"\1\1":
        return None
    at = 20
    while at + 4 <= len(data):
        kind, size = struct.unpack("!HH", data[at:at + 4])
        if kind == 0x20 and size >= 8 and data[at + 5] == 1:
            port = struct.unpack("!H", data[at + 6:at + 8])[0] ^ (COOKIE >> 16)
            return socket.inet_ntoa(struct.pack("!I", struct.unpack("!I", data[at + 8:at + 12])[0] ^ COOKIE)), port
        at += 4 + (size + 3) // 4 * 4
    return None


def send(s, data, to):
    try:
        s.sendto(data, to)
        return 1
    except OSError:
        return 0


def main():
    name, ip = card()
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((ip, 0))
    s.settimeout(0.1)
    if os.path.exists(PEER):
        os.remove(PEER)
    print(f"网卡 {name}", flush=True)
    mine, peer, asked, start = None, None, 0.0, time.time()
    while not peer:
        if time.time() - start > WAIT:
            sys.exit("等待对方地址超时")
        if time.time() - asked > (4 if mine else 0.7):  # also keeps the router's mapping open
            asked = time.time()
            for server in STUN:
                send(s, question(), server)
        try:
            answer = mapped(s.recv(1500))
        except OSError:
            answer = None
        if answer and answer != mine:
            if mine:
                print("注意: 公网端口变了", flush=True)
            mine = answer
            print(f"本机地址: {mine[0]}:{mine[1]}\n等待对方地址写入 {PEER}", flush=True)
        elif not mine and time.time() - start > 10:
            sys.exit("UDP 不通：没有 STUN 服务器回应")
        if mine and os.path.exists(PEER):
            text = re.search(r"(\d+\.\d+\.\d+\.\d+):(\d+)", open(PEER).read())
            peer = (text[1], int(text[2])) if text else None
    # The other side may start later, so go on until it has been heard for a while.
    sent = refused = heard = echoed = 0
    other = False
    first, last, end = None, 0.0, time.time() + WAIT
    print("开始互发…", flush=True)
    while time.time() < end:
        if time.time() - last >= 0.1:
            last = time.time()
            ok = send(s, b"DESK1" + struct.pack("!I", heard), peer)
            sent, refused = sent + ok, refused + 1 - ok
            if sent % 50 == 1:
                send(s, question(), STUN[0])
        try:
            data, source = s.recvfrom(1500)
        except OSError:
            data = b""
        if data[:5] == b"DESK1" and len(data) == 9:
            heard += 1
            echoed = max(echoed, struct.unpack("!I", data[5:])[0])
            other = other or source != peer
            if first is None:
                first = time.time()
                end = first + SEND
        if first is None and sent == 1200:  # two minutes without a sign
            break
    print(f"发出 {sent}，系统拒绝发送 {refused}，收到对方 {heard}，对方确认收到我 {echoed}"
          + ("，对方来自另一个端口" if other else ""))
    if heard and echoed:
        print("结论: 双向互通，两台之间的网络允许直连")
    elif heard:
        print("结论: 只能收到对方，对方收不到我")
    else:
        print("结论: 收不到对方。对方的包没有到达，或被本机防火墙、路由器拦截")


main()
