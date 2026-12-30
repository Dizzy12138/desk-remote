"""Temporary: one side of a DeskRTC connection between two runners. Signals travel as files."""
import fcntl, json, os, re, select, socket, struct, subprocess, sys, threading, time
role, mode, folder, program = sys.argv[1:5]
os.makedirs(folder, exist_ok=True)
STUN = ["162.159.207.0:3478", "74.125.250.129:19302"]
log = open(f"{folder}/log.txt", "a", buffering=1)
def say(*a): print(round(time.time() - t0, 1), *a, file=log)
t0 = time.time()
def sh(c):
    r = subprocess.run(c, shell=True, capture_output=True, text=True); return (r.stdout + r.stderr).strip()
swallowed = []
if mode != "plain":
    f = socket.socket(socket.PF_SYSTEM, socket.SOCK_DGRAM, 2)
    i = fcntl.ioctl(f, 0xC0644E03, struct.pack("<I96s", 0, b"com.apple.net.utun_control"))
    f.connect((struct.unpack("<I", i[:4])[0], 0)); name = f.getsockopt(2, 2, 32).rstrip(b"\0").decode()
    say(sh(f"ifconfig {name} inet 198.18.0.1 198.18.0.1 netmask 255.255.255.252 mtu 1500 up"))
    def drain():
        while True:
            p = f.recv(65535)
            if p[13] == 17: swallowed.append(socket.inet_ntoa(p[20:24]))
    threading.Thread(target=drain, daemon=True).start()
def route(ip):
    if mode != "plain": say(sh(f"route -n add -host {ip} 198.18.0.1"), sh(f"route -n get {ip} | grep interface"))
for s in STUN: route(s.split(":")[0])
env = {"HOME": os.environ["HOME"], "PATH": "/usr/bin:/bin", "DESK_STUN": ",".join("stun:" + s for s in STUN), "DESK_RTC_LOG": "1", "DESK_HOLD": "0" if mode == "tunnel" else "1"}
p = subprocess.Popen([program, "test-host" if role == "host" else "view", "150"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
def out():
    for line in p.stdout:
        with open(f"{folder}/out.jsonl", "a") as f: f.write(line)
        s = json.loads(line); say("local", s["kind"], s["value"] if s["kind"] == "ice" else "")
def err():
    for line in p.stderr:
        if re.match(r"path |ice|P2P|t_ms|presented|first|egress", line): say(line.strip()[:300])
        elif re.search(r"onnection|timeout|error|fail", line, re.I): say("rtc", line.strip()[:260])
for t in (out, err): threading.Thread(target=t, daemon=True).start()
done = 0
while p.poll() is None:
    try: lines = open(f"{folder}/in.jsonl").read().splitlines()
    except FileNotFoundError: lines = []
    for line in lines[done:]:
        s = json.loads(line)
        if s["kind"] == "ice":
            say("remote", s["value"])
            if "srflx" in s["value"]: route(s["value"].split()[4])
        p.stdin.write(line + "\n"); p.stdin.flush()
    done = len(lines); time.sleep(0.2)
time.sleep(1); say("exit", p.returncode, "swallowed", len(swallowed), {x: swallowed.count(x) for x in set(swallowed)}); open(f"{folder}/done", "w").write(str(p.returncode))
