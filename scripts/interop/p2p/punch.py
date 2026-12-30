"""Temporary: which order of first packets opens two NATs. Plain UDP, eight sockets for each way."""
import json, os, re, select, socket, struct, subprocess, sys, time
role, peer, tag = sys.argv[1:4]
STUN = [("162.159.207.0", 3478), ("74.125.250.129", 19302)]
WAYS = ["together", "a-first", "b-first", "a-first-short", "b-first-short", "together-again"]
EACH, LEAD = 8, 8
route = subprocess.run("route -n get default", shell=True, capture_output=True, text=True).stdout
card = re.search(r"interface: (\S+)", route)[1]
ip = subprocess.run(["ipconfig", "getifaddr", card], capture_output=True, text=True).stdout.strip()
socks = []
for k in range(len(WAYS) * EACH):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind((ip, 0)); s.setblocking(False); socks.append(s)
where = {s: n for n, s in enumerate(socks)}
public = [{} for _ in socks]   # by STUN server, every answer
got = [[] for _ in socks]      # (time, source)
first = [None] * len(socks); echoed = [False] * len(socks)
def ask():
    for s in socks:
        for t in STUN:
            try: s.sendto(struct.pack("!HHI", 1, 0, 0x2112A442) + os.urandom(12), t)
            except OSError: pass
def read(t):
    for s in select.select(socks, [], [], t)[0]:
        n = where[s]
        while True:
            try: d, src = s.recvfrom(2000)
            except OSError: break
            if d[:2] == b"\1\1":
                at = 20
                while at + 4 <= len(d):
                    kind, size = struct.unpack("!HH", d[at:at + 4])
                    if kind == 0x20:
                        p = struct.unpack("!H", d[at + 6:at + 8])[0] ^ 0x2112
                        a = socket.inet_ntoa(struct.pack("!I", struct.unpack("!I", d[at + 8:at + 12])[0] ^ 0x2112A442))
                        v = public[n].setdefault(src[0], [])
                        if [a, p] not in v: v.append([a, p])
                    at += 4 + (size + 3) // 4 * 4
            elif d[:4] == b"DESK":
                got[n].append(src); first[n] = first[n] or time.time(); echoed[n] = echoed[n] or d[4:5] == b"1"
def spend(sec, every=4):
    end, last = time.time() + sec, 0
    while time.time() < end:
        if time.time() - last > every: last = time.time(); ask()
        read(0.05)
spend(3, 1)
mine = [next(iter(p.values()))[0] if p else None for p in public]
print("card", card, "answers", sum(bool(p) for p in public), "public ips", sorted({m[0] for m in mine if m}), "same port kept", sum(m[1] == s.getsockname()[1] for m, s in zip(mine, socks) if m), "differs between servers", sum(len({tuple(x) for v in p.values() for x in v}) > 1 for p in public), flush=True)
os.makedirs("x", exist_ok=True); json.dump({"at": time.time(), "mine": mine}, open("x/tmp", "w")); os.rename("x/tmp", "x/mine.json")
end = time.time() + 1500
while not os.path.exists("x/peer/mine.json"):
    if time.time() > end: sys.exit("no peer")
    spend(1)
time.sleep(0.5); other = json.load(open("x/peer/mine.json")); my = json.load(open("x/mine.json"))
begin = max(other["at"], my["at"]) + 90
print("starting in", round(begin - time.time(), 1), "s; peer ips", sorted({m[0] for m in other["mine"] if m}), flush=True)
while time.time() < begin: spend(min(1, max(0.01, begin - time.time())))
sent = [0] * len(socks); last = stun = 0
while time.time() < begin + LEAD + 15:
    now = time.time()
    if now - stun > 4: stun = now; ask()
    if now - last > 0.2:
        last = now
        for n, s in enumerate(socks):
            way = WAYS[n // EACH]; early = now < begin + LEAD; lead = way.startswith(role + "-first")
            if not other["mine"][n] or (early and not lead): continue
            short = early and way.endswith("short")
            if short: s.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, 5)
            try: s.sendto(b"DESK" + (b"1" if got[n] else b"0"), tuple(other["mine"][n])); sent[n] += 1
            except OSError: pass
            if short: s.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, 64)
    read(0.05)
for w, way in enumerate(WAYS):
    r = range(w * EACH, w * EACH + EACH)
    print(f"RESULT {tag} {role} {way:15} heard {sum(bool(got[n]) for n in r)}/{EACH} both ways {sum(echoed[n] for n in r)}/{EACH}"
          f" after {[round(first[n] - begin - LEAD, 1) if first[n] else None for n in r]}"
          f" from another address {sum(any(list(x) != other['mine'][n] for x in got[n]) for n in r)}"
          f" public ips {[m[0].split('.')[-1] if m else None for m in (mine[n] for n in r)]} peer {[m[0].split('.')[-1] if m else None for m in (other['mine'][n] for n in r)]}"
          f" mapping changed {sum(len({tuple(x) for v in public[n].values() for x in v}) > 1 for n in r)}", flush=True)
