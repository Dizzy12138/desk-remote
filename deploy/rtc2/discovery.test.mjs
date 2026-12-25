import test from 'node:test';
import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { createSocket } from 'node:dgram';
import { once } from 'node:events';
import { crc32 } from 'node:zlib';
import { discovery, reply } from './discovery.mjs';

const request = Buffer.concat([Buffer.from('000100002112a442','hex'), randomBytes(12)]);
const source = {address:'127.0.0.1',port:5000,family:'IPv4'};
test('Binding accepts a valid fingerprint only at the end', () => {
  const packet = Buffer.concat([request, Buffer.from('8028000400000000','hex')]);
  packet.writeUInt16BE(8,2);
  packet.writeUInt32BE((crc32(packet.subarray(0,20)) ^ 0x5354554e) >>> 0,24);
  assert.equal(reply(packet, source).length, 32);
  packet[27] ^= 1;
  assert.equal(reply(packet, source), undefined);
});
test('No TURN, replies, extra data, invalid lengths or destination attributes', () => {
  for (const method of [3,4,6,7,8,9,0x101,0x111]) {
    const packet = Buffer.from(request);
    packet.writeUInt16BE(method);
    assert.equal(reply(packet, source), undefined);
  }
  for (const packet of [Buffer.alloc(0), request.subarray(0,19), Buffer.concat([request, request])])
    assert.equal(reply(packet, source), undefined);
  for (const extra of ['00120000','80220020','00060000','80280000']) {
    const packet = Buffer.concat([request, Buffer.from(extra,'hex')]);
    packet.writeUInt16BE(4,2);
    assert.equal(reply(packet, source), undefined);
  }
});
test('UDP maps only the originating socket', {timeout:3000}, async t => {
  const host = discovery(), client = createSocket('udp4');
  host.bind(0,'127.0.0.1');
  t.after(()=>host.close());
  await once(host,'listening');
  const received = once(client,'message');
  client.send(request,host.address().port,'127.0.0.1');
  t.after(()=>client.close());
  const [data] = await received;
  assert.equal(data.length,32);
  assert.deepEqual(data.subarray(4,20),request.subarray(4,20));
  assert.equal(data.readUInt16BE(26)^0x2112,client.address().port);
  assert.equal(data.readUInt32BE(28)^0x2112a442,0x7f000001);
});
