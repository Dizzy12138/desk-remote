// Temporary: the Mac media program directly connected to Chrome. node mac-try.mjs <DeskRTC> <mode> <seconds|session>
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { createRequire } from 'node:module';
const { chromium } = createRequire(import.meta.url)('playwright');
const [program, mode, length] = process.argv.slice(2);
const browser = await chromium.launch({ channel: 'chrome', args: ['--disable-features=WebRtcHideLocalIpsWithMdns'] });
const page = await browser.newPage();
await page.goto('about:blank');
const child = spawn(program, [mode, length], { env: { ...process.env, DESK_RTC_LOG: '1' } });
let log = '';
child.stderr.on('data', d => { log += d; });
child.stdin.on('error', () => {});
await page.exposeFunction('toHost', line => { child.stdin.write(line + '\n'); });
await page.evaluate(() => {
  const pc = window.pc = new RTCPeerConnection();
  for (const [name, id] of [['desk.input.v1', 0], ['desk.sound.v1', 2]]) pc.createDataChannel(name, { negotiated: true, id });
  const video = document.body.appendChild(document.createElement('video')); video.muted = true; video.autoplay = true;
  pc.ontrack = e => { video.srcObject = new MediaStream([e.track]); };
  pc.onicecandidate = ({ candidate: c }) => { if (c?.candidate && / udp /i.test(c.candidate)) toHost(JSON.stringify({ kind: 'ice', value: c.candidate })); };
  const waiting = [];
  window.fromHost = async ({ kind, value }) => {
    if (kind === 'ice') { if (window.answered) await pc.addIceCandidate({ candidate: value, sdpMLineIndex: 0 }); else waiting.push(value); return; }
    window.offer = value;
    await pc.setRemoteDescription({ type: 'offer', sdp: value });
    const answer = await pc.createAnswer();
    await toHost(JSON.stringify({ kind: 'answer', value: answer.sdp }));
    window.answer = answer.sdp;
    await pc.setLocalDescription(answer);
    window.answered = true;
    for (const c of waiting) await pc.addIceCandidate({ candidate: c, sdpMLineIndex: 0 });
  };
});
createInterface({ input: child.stdout }).on('line', line => page.evaluate(m => window.fromHost(m), JSON.parse(line)).catch(e => console.log(e.message)));
await new Promise(r => setTimeout(r, 11000));
console.log(`##### ${mode}: width ${await page.evaluate(() => document.querySelector('video').videoWidth)}`);
console.log(await page.evaluate(() => (window.answer ?? 'no answer').split('\r\n').filter(l => /^m=|^a=(rtpmap|fmtp|recvonly|inactive|sendrecv)/.test(l)).join('\n')));
console.log(await page.evaluate(async () => JSON.stringify([...(await pc.getStats()).values()].filter(r => r.type === 'inbound-rtp'))));
const seen = {};
console.log(log.split('\n').filter(l => /^(capture|captured|ice=)|encod|H264|adapter\.cc|Dropp|paus|suspend|send_stream|pacing|timestamp/i.test(l)).map(l => l.slice(0, 300))
  .filter(l => (seen[l.replace(/\d+/g, '')] = (seen[l.replace(/\d+/g, '')] ?? 0) + 1) <= 3).slice(0, 60).join('\n'));
child.stdin.end(); await browser.close(); setTimeout(() => child.kill(), 500).unref(); process.exit(0);
