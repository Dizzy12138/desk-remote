#!/usr/bin/env python3
"""检查这台电脑所在的网络是否适合直连。只读，不改任何设置，不需要管理员权限。

python3 scripts/nat-check.py

从每块真实网卡向几台公共 STUN 服务器询问“我的公网端口是多少”。各服务器看到的端口相同，直连容易成功；
不同则说明路由器对每个目标换端口（对称 NAT），两边都这样时直连基本不可能。
域名直接经真实网卡查询，避免代理返回的虚假地址（198.18.x.x）。输出只含公网 IP 的末段。
"""
import ipaddress
import os
import re
import socket
import struct
import subprocess
import time

COOKIE = 0x2112A442
SERVERS = [("测试服务器", "183.195.251.174", 44206), ("Cloudflare", "stun.cloudflare.com", 3478),
           ("Google", "stun.l.google.com", 19302), ("小米", "stun.miwifi.com", 3478),
           ("哔哩哔哩", "stun.chat.bilibili.com", 3478)]
RESOLVERS = ["223.5.5.5", "119.29.29.29", "1.1.1.1"]


def cards():
    """(name, IPv4) of real network cards: no loopback, tunnel, self-assigned or synthetic addresses."""
    text = subprocess.run(["ifconfig"], capture_output=True, text=True, check=True).stdout
    for block in re.split(r"\n(?=\S)", text):
        name, flags = block.split(":")[0], block.split("\n")[0]
        if "LOOPBACK" in flags or "POINTOPOINT" in flags or name.startswith("bridge"):
            continue
        for ip in re.findall(r"\binet (\d+\.\d+\.\d+\.\d+)", block):
            if not ip.startswith("169.254."):
                yield name, ip


def bound(ip):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((ip, 0))
    return s


def lookup(name, source):
    """A record, asked through the real network card."""
    if re.fullmatch(r"[\d.]+", name):
        return name
    ident = os.urandom(2)
    question = b"".join(bytes([len(p)]) + p.encode() for p in name.split(".")) + b"\0\0\1\0\1"
    with bound(source) as s:
        s.settimeout(1.5)
        for resolver in RESOLVERS:
            try:
                s.sendto(ident + b"\1\0\0\1\0\0\0\0\0\0" + question, (resolver, 53))
                data = s.recv(1500)
            except OSError:
                continue
            at = 12 + len(question)
            while data[:2] == ident and at + 12 <= len(data):
                while data[at] and data[at] < 192:
                    at += data[at] + 1
                at += 2 if data[at] else 1
                kind, _, _, size = struct.unpack("!HHIH", data[at:at + 10])
                at += 10
                if kind == 1 and size == 4:
                    return socket.inet_ntoa(data[at:at + 4])
                at += size
    return None


def mapped(data, ident):
    if len(data) < 20 or data[:2] != b"\1\1" or data[8:20] != ident:
        return None
    at = 20
    while at + 4 <= len(data):
        kind, size = struct.unpack("!HH", data[at:at + 4])
        if kind == 0x20 and size >= 8 and data[at + 5] == 1:
            port = struct.unpack("!H", data[at + 6:at + 8])[0] ^ (COOKIE >> 16)
            return str(ipaddress.ip_address(struct.unpack("!I", data[at + 8:at + 12])[0] ^ COOKIE)), port
        at += 4 + (size + 3) // 4 * 4
    return None


def check(name, ip):
    print(f"\n网卡 {name}")
    servers = [(label, lookup(host, ip), port) for label, host, port in SERVERS]
    waiting, found = {}, {}
    with bound(ip) as s:
        print(f"  本机端口 {s.getsockname()[1]}")
        s.settimeout(0.2)
        for _ in range(4):
            for label, address, port in servers:
                if address and label not in found:
                    ident = os.urandom(12)
                    waiting[ident] = label
                    try:
                        s.sendto(struct.pack("!HHI", 1, 0, COOKIE) + ident, (address, port))
                    except OSError:
                        pass
            end = time.time() + 0.8
            while time.time() < end:
                try:
                    data = s.recv(1500)
                except OSError:
                    continue
                label = waiting.get(data[8:20])
                answer = mapped(data, data[8:20])
                if label and answer:
                    found[label] = answer
    for label, address, _ in servers:
        if label in found:
            public, port = found[label]
            inner = not ipaddress.ip_address(public).is_global
            print(f"  {label}: 公网端口 {port}，公网 IP 末段 .{public.split('.')[-1]}" + ("（这是内网地址）" if inner else ""))
        else:
            print(f"  {label}: " + ("没有回应" if address else "域名查不到"))
    outside = {a for a in found.values() if ipaddress.ip_address(a[0]).is_global}
    if len(found) < 2:
        print("  结论: 回应太少，无法判断" if found else "  结论: UDP 不通")
    elif len(outside) > 1:
        print("  结论: 端口会变（对称 NAT），不利于直连")
    else:
        print("  结论: 端口固定，适合直连")


for card in cards():
    check(*card)
