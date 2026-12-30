"""Does what a socket sent before change where macOS routes the next packet?"""
import fcntl, os, re, select, socket, struct, subprocess, threading, time
def sh(c):
    r = subprocess.run(c, shell=True, capture_output=True, text=True); return (r.stdout + r.stderr).strip()
A, B = ("162.159.207.0", 3478), ("74.125.250.129", 19302)
card = re.search(r"interface: (\S+)", sh("route -n get default"))[1]; gw = re.search(r"gateway: (\S+)", sh("route -n get default"))[1]
src = sh("ipconfig getifaddr " + card); idx = socket.if_nametoindex(card); lan = gw.rsplit(".", 1)[0] + ".77"
f = socket.socket(socket.PF_SYSTEM, socket.SOCK_DGRAM, 2)
i = fcntl.ioctl(f, 0xC0644E03, struct.pack("<I96s", 0, b"com.apple.net.utun_control")); f.connect((struct.unpack("<I", i[:4])[0], 0))
tun = f.getsockopt(2, 2, 32).rstrip(b"\0").decode(); seen = []
sh(f"ifconfig {tun} inet 198.18.0.1 198.18.0.1 netmask 255.255.255.252 mtu 1500 up")
def drain():
    while True:
        p = f.recv(65535)
        if p[13] == 17: seen.append(socket.inet_ntoa(p[20:24]))
threading.Thread(target=drain, daemon=True).start()
q = lambda: struct.pack("!HHI", 1, 0, 0x2112A442) + os.urandom(12)
def run(name, before, hold):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind((src, 0)); s.settimeout(0.8)
    if hold: s.setsockopt(0, 25, idx)
    notes = []
    for to in before:
        try: s.sendto(q(), to)
        except OSError as e: notes.append(f"{to[0]}:{e.errno}")
    time.sleep(0.4)
    s.setblocking(False)
    try:
        while True: s.recv(999)
    except OSError: pass
    s.settimeout(0.8); seen.clear(); got = 0
    for _ in range(3):
        try: s.sendto(q(), B); s.recvfrom(999); got += 1
        except OSError as e: notes.append(repr(e)[:40])
    print(f"  {name:22} held={hold} replies={got}/3 in_tunnel={seen.count(B[0])} {notes}", flush=True)
orders = {"nothing": [], "other public": [A], "loopback": [("127.0.0.1", 9999)], "own address": [(src, 9999)], "LAN": [(lan, 9999)],
          "public, loopback": [A, ("127.0.0.1", 9999)], "public, LAN": [A, (lan, 9999)], "LAN, public": [(lan, 9999), A]}
for style in ("host routes", "split routes"):
    nets = [f"-host {A[0]}", f"-host {B[0]}"] if style == "host routes" else ["-net " + n for n in ("1.0.0.0/8", "2.0.0.0/7", "4.0.0.0/6", "8.0.0.0/5", "16.0.0.0/4", "32.0.0.0/3", "64.0.0.0/2", "128.0.0.0/1")]
    for n in nets: sh(f"route -n add {n} 198.18.0.1")
    print(style, sh(f"route -n get {B[0]} | grep interface"))
    for hold in (0, 1):
        for name, before in orders.items(): run(name, before, hold)
    for n in nets: sh(f"route -n delete {n} 198.18.0.1")
