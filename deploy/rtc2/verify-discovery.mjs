// Run from outside the gateway after UDP 44206 has been mapped and the isolated responder started.
import { randomBytes } from 'node:crypto';
import { createSocket } from 'node:dgram';
import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import assert from 'node:assert/strict';

const target = new URL(readFileSync(new URL('./origin',import.meta.url),'utf8').trim());
assert.equal(target.origin, 'https://desk2-test.dizzyma.com:44206');
const request = Buffer.concat([Buffer.from('000100002112a442','hex'), randomBytes(12)]);
const socket = createSocket('udp4');
try {
  const connected = once(socket,'connect',{signal:AbortSignal.timeout(5000)});
  socket.connect(Number(target.port),target.hostname);
  await connected;
  const answer = once(socket,'message',{signal:AbortSignal.timeout(4000)});
  socket.send(request);
  const retry = setInterval(()=>socket.send(request),1000);
  const [packet] = await answer.finally(()=>clearInterval(retry));
  assert.equal(packet.length,32);
  assert.equal(packet.readUInt32BE(),0x0101000c);
  assert(packet.subarray(4,20).equals(request.subarray(4,20)));
  assert.equal(packet.readUInt32BE(20),0x00200008);
  assert.equal(packet[25],1);
  assert((packet.readUInt16BE(26)^0x2112) > 0);
  console.log('已验证 Lab UDP 地址发现。两端能否直连仍需实际建立 ICE。');
} catch {
  console.error('Lab UDP 地址发现未通过，请检查独立映射、网络和服务状态。');
  process.exitCode = 1;
} finally {
  try { socket.close(); } catch {}
}
