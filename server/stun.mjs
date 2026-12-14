// IPv4 address discovery for the bundled network engine. Only answer its
// exact STUN Binding request. No TURN allocation, destination or payload.
import { createSocket } from 'node:dgram';
import { crc32 } from 'node:zlib';
import { pathToFileURL } from 'node:url';

const cookie = 0x2112a442;
const attributes = Buffer.from('802200087461696c6e6f646580280004', 'hex');

export function bindingReply(packet, source) {
  if (packet.length !== 40 || packet.readUInt32BE(0) !== 0x00010014 ||
      packet.readUInt32BE(4) !== cookie || !packet.subarray(20, 36).equals(attributes) ||
      packet.readUInt32BE(36) !== ((crc32(packet.subarray(0, 32)) ^ 0x5354554e) >>> 0) ||
      source.family !== 'IPv4' || source.port === 0) return null;
  const reply = Buffer.alloc(32);
  reply.writeUInt32BE(0x0101000c);
  packet.copy(reply, 4, 4, 20);
  reply.writeUInt32BE(0x00200008, 20);
  reply[25] = 1;
  reply.writeUInt16BE(source.port ^ 0x2112, 26);
  const octets = source.address.split('.');
  for (let i = 0; i < 4; i++) reply[28 + i] = Number(octets[i]) ^ packet[4 + i];
  return reply;
}

export function discoverySocket() {
  const socket = createSocket('udp4');
  socket.on('message', (packet, source) => {
    const response = bindingReply(packet, source);
    // The response is smaller than the request and only goes to the sender.
    if (response) socket.send(response, source.port, source.address, () => {});
  });
  return socket;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const socket = discoverySocket();
  socket.bind(Number(process.env.DESK_STUN_PORT || 3478), process.env.DESK_STUN_BIND || '127.0.0.1');
  process.once('SIGTERM', () => socket.close());
}
