import fcntl, os, re, select, socket, struct, subprocess, threading, time
def sh(c): 
    r=subprocess.run(c,shell=True,capture_output=True,text=True); return (r.stdout+r.stderr).strip()
servers=[(socket.gethostbyname(n),p) for n,p in [("stun.cloudflare.com",3478),("stun.l.google.com",19302)]]
card=re.search(r"interface: (\S+)",sh("route -n get default"))[1]; gw=re.search(r"gateway: (\S+)",sh("route -n get default"))[1]
src=sh("ipconfig getifaddr "+card); idx=socket.if_nametoindex(card)
print(sh("sw_vers -productVersion"),card,gw,src,idx,servers); print(sh("netstat -rn -f inet; scutil --nwi; ifconfig -l; sysctl net.inet.ip.check_interface net.inet.ip.scopedroute net.inet.ip.forwarding"))
seen=[]
class Tun:
    def __init__(s,mode):
        s.f=socket.socket(socket.PF_SYSTEM,socket.SOCK_DGRAM,2)
        i=fcntl.ioctl(s.f,0xC0644E03,struct.pack("<I96s",0,b"com.apple.net.utun_control"))
        s.f.connect((struct.unpack("<I",i[:4])[0],0)); s.n=s.f.getsockopt(2,2,32).rstrip(b"\0").decode()
        s.on=True
        print(sh(f"ifconfig {s.n} inet 198.18.0.1 "+("198.18.0.1" if mode!="peer" else "198.18.0.2")+" netmask 255.255.255.252 mtu 1500 up"))
        threading.Thread(target=s.d,daemon=True).start()
        nets=[] if mode=="none" else {"iface":["0.0.0.0/1","128.0.0.0/1"]}.get(mode,["1.0.0.0/8","2.0.0.0/7","4.0.0.0/6","8.0.0.0/5","16.0.0.0/4","32.0.0.0/3","64.0.0.0/2","128.0.0.0/1"])
        to={"iface":"-interface "+s.n,"gateway":"198.18.0.1","peer":"198.18.0.2","none":""}[mode]
        for n in nets: print(sh(f"route -n add -net {n} {to}"))
    def d(s):
        while s.on:
            if select.select([s.f],[],[],.2)[0]:
                p=s.f.recv(65535)
                if len(p)>28: seen.append((p[13],socket.inet_ntoa(p[16:20]),socket.inet_ntoa(p[20:24])))
    def close(s): s.on=False; time.sleep(.3); s.f.close(); time.sleep(.5)
def ask(name,server,opts,bind=src):
    seen.clear(); out=[]
    with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as s:
        for o in opts:
            if o=="bind": s.bind((bind,0))
            if o=="held": s.setsockopt(0,25,idx)
        s.settimeout(1)
        for _ in range(2):
            try: s.sendto(struct.pack("!HHI",1,0,0x2112A442)+os.urandom(12),server); out.append("reply" if s.recv(512) else "")
            except OSError as e: out.append(repr(e))
        me=s.getsockname()
    print(f"  {name:12} {server[0]:16} {out} from={me} in_tunnel={sum(1 for x in seen if x[2]==server[0])}",flush=True)
def all():
    for sv in servers:
        ask("plain",sv,["bind"]); ask("bind,held",sv,["bind","held"]); ask("held,bind",sv,["held","bind"]); ask("held only",sv,["held"])
print("NO TUNNEL"); all()
t=Tun("gateway")
try:
    print("MODE split"); all()
finally: t.close()
for scoped in (True,False):
    print("MODE replaced default, scoped en0 default =",scoped)
    t=Tun("none")
    try:
        print(sh("route -n delete default"))
        print(sh("route -n add default 198.18.0.1"))
        if scoped: print(sh(f"route -n add -ifscope {card} default {gw}"))
        print(sh("netstat -rn -f inet | grep -E 'default|utun'")); all()
    finally:
        sh(f"route -n delete -ifscope {card} default"); sh("route -n delete default"); print(sh(f"route -n add default {gw}")); t.close()
print("AFTER"); all()
