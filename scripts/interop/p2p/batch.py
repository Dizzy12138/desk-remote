"""Temporary: six DeskRTC connections at once between two runners, with and without opening the way first."""
import collections, fcntl, json, os, re, socket, struct, subprocess, sys, threading, time
role, mode, folder, program = sys.argv[1:5]
STUN = ["162.159.207.0:3478", "74.125.250.129:19302"]
COUNT = 6
HOPS = [0, 5, 3, 8, 5, 0]
t0 = time.time()
sh = lambda c: subprocess.run(c, shell=True, capture_output=True, text=True)
swallowed, routed = collections.Counter(), set()
if mode == "tunnel":
    f = socket.socket(socket.PF_SYSTEM, socket.SOCK_DGRAM, 2)
    i = fcntl.ioctl(f, 0xC0644E03, struct.pack("<I96s", 0, b"com.apple.net.utun_control"))
    f.connect((struct.unpack("<I", i[:4])[0], 0)); name = f.getsockopt(2, 2, 32).rstrip(b"\0").decode()
    sh(f"ifconfig {name} inet 198.18.0.1 198.18.0.1 netmask 255.255.255.252 mtu 1500 up")
    def drain():
        while True:
            p = f.recv(65535)
            if len(p) > 28 and p[13] == 17: swallowed[(struct.unpack("!H", p[24:26])[0], socket.inet_ntoa(p[20:24]))] += 1
    threading.Thread(target=drain, daemon=True).start()
def route(ip):
    if mode == "tunnel" and ip not in routed:
        routed.add(ip); sh(f"route -n add -host {ip} 198.18.0.1")
        print("route", len(routed), sh(f"route -n get {ip} | grep interface").stdout.strip(), flush=True)
for s in STUN: route(s.split(":")[0])
lock = threading.Lock()
class One:
    def __init__(self, n):
        self.n, self.held, self.ips, self.ports, self.theirs = n, HOPS[n], [], set(), []
        self.path = self.ice = ""; self.checking = self.connected = None; self.states = []
        env = {"HOME": os.environ["HOME"], "PATH": "/usr/bin:/bin", "DESK_STUN": ",".join("stun:" + s for s in STUN), "DESK_RTC_LOG": "1", "DESK_OPEN_HOPS": str(self.held), "DESK_OPEN_WAIT_MS": "30000"}
        self.p = subprocess.Popen([program, "test-host" if role == "host" else "view", "150"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        threading.Thread(target=self.out, daemon=True).start(); threading.Thread(target=self.err, daemon=True).start()
    def out(self):
        for line in self.p.stdout:
            s = json.loads(line)
            if s["kind"] == "ice" and "srflx" in s["value"]:
                v = s["value"].split(); self.ips.append(v[4]); self.ports.add(int(v[11]))
            with lock, open(f"{folder}/out.jsonl", "a") as f: f.write(json.dumps([self.n, line]) + "\n")
    def err(self):
        for line in self.p.stderr:
            if line.startswith("path "): self.path = line.strip()
            elif line.startswith("ice=") : self.ice = line.split()[0]; self.connected = self.connected or time.time()
            elif line.startswith("ice_state="):
                self.states.append(line.strip()[10:])
                if self.states[-1] == "1": self.checking = time.time()
                if self.states[-1] in "23": self.connected = self.connected or time.time()
    def give(self, line):
        s = json.loads(line)
        if s["kind"] == "ice" and "srflx" in s["value"]: ip = s["value"].split()[4]; self.theirs.append(ip); route(ip)
        self.p.stdin.write(line.rstrip("\n") + "\n"); self.p.stdin.flush()
all_ = [One(n) for n in range(COUNT)]
while not os.path.exists(f"{folder}/in.jsonl"):
    if time.time() - t0 > 170: sys.exit("no signals")
    time.sleep(0.2)
for row in open(f"{folder}/in.jsonl"):
    n, line = json.loads(row); all_[n].give(line)
time.sleep(38 if role == "view" else 28)
for o in all_:
    took = f"{o.connected - o.checking:.1f}s" if o.connected and o.checking else "-"
    lost = sum(c for (port, ip), c in swallowed.items() if port in o.ports)
    print(f"RESULT {mode} {role} #{o.n} hops={o.held} {'CONNECTED' if o.connected else 'FAILED'} {took} states={','.join(o.states)} {o.ice} mine={o.ips} theirs={o.theirs} in_tunnel={lost} | {o.path}", flush=True)
for o in all_: o.p.kill()
print("tunnel total", sum(swallowed.values()), {ip: sum(c for (_, i), c in swallowed.items() if i == ip) for _, ip in swallowed}, flush=True)
