import assert from 'node:assert/strict';
import { createSocket } from 'node:dgram';
import { once } from 'node:events';
import test from 'node:test';
import { crc32 } from 'node:zlib';
import { bindingReply, discoverySocket } from '../stun.mjs';

function request() {
  const data = Buffer.from('000100142112a4420102030405060708090a0b0c802200087461696c6e6f64658028000400000000', 'hex');
  data.writeUInt32BE((crc32(data.subarray(0, 32)) ^ 0x5354554e) >>> 0, 36);
  return data;
}

test('UDP discovery only returns the source mapping and transaction ID', { timeout: 3000 }, async t => {
  const server = discoverySocket();
  const device = createSocket('udp4');
  server.bind(0, '127.0.0.1');
  t.after(() => server.close());
  await once(server, 'listening');
  const result = once(device, 'message');
  device.send(request(), server.address().port, '127.0.0.1');
  t.after(() => device.close());
  const [response] = await result;
  assert.equal(response.length, 32);
  assert.equal(response.subarray(0, 26).toString('hex'), '0101000c2112a4420102030405060708090a0b0c002000080001');
  assert.equal(response.readUInt16BE(26) ^ 0x2112, device.address().port);
  assert.equal(response.readUInt32BE(28) ^ 0x2112a442, 0x7f000001);
});

test('discovery rejects TURN, arbitrary payloads, malformed and oversized packets', () => {
  const source = { family: 'IPv4', address: '192.0.2.1', port: 54321 };
  const allocate = request();
  allocate.writeUInt16BE(3);
  allocate.writeUInt32BE((crc32(allocate.subarray(0, 32)) ^ 0x5354554e) >>> 0, 36);
  for (const packet of [allocate, Buffer.alloc(0), Buffer.alloc(40), Buffer.concat([request(), request()])]) {
    assert.equal(bindingReply(packet, source), null);
  }
  for (let i = 0; i < 40; i++) {
    const corrupt = request();
    corrupt[i] ^= 1;
    assert.equal(bindingReply(corrupt, source), null);
  }
});
