// Lab-only IPv4 Binding responder. No external destinations, sessions or packet logs.
import { createSocket } from 'node:dgram';
import { crc32 } from 'node:zlib';
import { pathToFileURL } from 'node:url';

const cookie = 0x2112a442;
export function reply(packet, source) {
  if (packet.length < 20 || packet.length > 256 || packet.length % 4 ||
      packet.readUInt16BE() !== 1 || packet.readUInt16BE(2) !== packet.length - 20 ||
      packet.readUInt32BE(4) !== cookie || source.family !== 'IPv4' || !source.port) return;
  for (let at = 20; at < packet.length;) {
    const type = packet.readUInt16BE(at), size = packet.readUInt16BE(at + 2);
    const end = at + 4 + ((size + 3) & ~3);
    if (end > packet.length) return;
    if (type === 0x8028) {
      if (size !== 4 || end !== packet.length ||
          packet.readUInt32BE(at + 4) !== ((crc32(packet.subarray(0, at)) ^ 0x5354554e) >>> 0)) return;
    } else if (type !== 0x8022) return;
    at = end;
  }
  const data = Buffer.alloc(32);
  data.writeUInt32BE(0x0101000c);
  packet.copy(data, 4, 4, 20);
  data.writeUInt32BE(0x00200008, 20);
  data[25] = 1;
  data.writeUInt16BE(source.port ^ 0x2112, 26);
  source.address.split('.').forEach((n, i) => { data[28+i] = Number(n) ^ packet[4+i]; });
  return data;
}

export function discovery() {
  const socket = createSocket('udp4');
  let second = -1, total = 0;
  const counts = new Map();
  socket.on('message', (packet, source) => {
    const now = Math.floor(performance.now() / 1000);
    if (now !== second) { second = now; total = 0; counts.clear(); }
    if (total >= 128) return;
    const subnet = source.address.slice(0, source.address.lastIndexOf('.'));
    const count = counts.get(subnet) || 0;
    if (count >= 24) return;
    const data = reply(packet, source);
    if (!data) return;
    total++;
    counts.set(subnet, count + 1);
    socket.send(data, source.port, source.address, () => {});
  });
  return socket;
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  discovery().bind(3478, '0.0.0.0');
}
