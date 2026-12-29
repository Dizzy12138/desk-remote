// Stands in for a shared computer in browser tests: the host side of the 2.0 protocol with a drawn picture. The input it
// receives is in window.received, and window.allow() grants control.
export async function serveHost(page, base, host, lease) {
  await page.goto(`${base}/status`);
  await page.evaluate(async ({ host, lease }) => {
    const canvas = document.createElement('canvas');
    canvas.width = 1280;
    canvas.height = 720;
    const context = canvas.getContext('2d');
    let n = 0;
    setInterval(() => {
      context.fillStyle = '#1d4e89';
      context.fillRect(0, 0, 1280, 720);
      context.fillStyle = '#fff';
      context.font = '64px sans-serif';
      context.fillText(`Remote Mac ${n += 1}`, 80, 140);
      context.fillRect((n * 9) % 1280, 400, 90, 90);
    }, 16);
    const pc = new RTCPeerConnection();
    const input = pc.createDataChannel('desk.input.v1', { negotiated: true, id: 0 });
    const sound = pc.createDataChannel('desk.sound.v1', { negotiated: true, id: 2, ordered: false, maxRetransmits: 0 });
    input.binaryType = 'arraybuffer';
    window.received = [];
    const send = kind => input.send(new TextEncoder().encode(JSON.stringify({ kind, x: 0, y: 0, code: 0, flags: 0, delta: 0 })));
    // The channel opens a moment after the network path connects.
    const opened = new Promise((resolve, reject) => {
      input.onopen = () => { send('viewOnly'); resolve(); };
      setTimeout(() => reject(new Error('the input channel did not open')), 60_000);
    });
    opened.catch(() => {});
    window.allow = () => opened.then(() => send('allowed'));
    input.onmessage = ({ data }) => window.received.push(JSON.parse(new TextDecoder().decode(data)));
    let sequence = 0;
    setInterval(() => {
      if (sound.readyState !== 'open') return;
      const packet = new DataView(new ArrayBuffer(964));
      packet.setUint32(0, sequence += 1, true);
      for (let i = 0; i < 480; i += 1) packet.setInt16(4 + i * 2, Math.sin(i / 12) * 8000, true);
      sound.send(packet.buffer);
    }, 5);
    pc.addTransceiver(canvas.captureStream(60).getVideoTracks()[0], { direction: 'sendonly' });
    const outgoing = [];
    pc.onicecandidate = ({ candidate }) => {
      if (candidate?.candidate && / udp /i.test(candidate.candidate)) outgoing.push({ kind: 'ice', value: candidate.candidate });
    };
    const offer = await pc.createOffer();
    outgoing.push({ kind: 'offer', value: offer.sdp });
    await pc.setLocalDescription(offer);
    let sent = 0;
    let after = 0;
    window.peer = pc;
    const poll = async () => {
      const response = await fetch(`/v1/host/sessions/${lease}/rtc`, {
        method: 'POST', headers: { authorization: `Bearer ${host}`, 'content-type': 'application/json' },
        body: JSON.stringify({ offset: sent, after, messages: outgoing.slice(sent) }),
      });
      if (!response.ok) { window.ended = response.status; return; }
      const reply = await response.json();
      sent = reply.sent;
      after += reply.messages.length;
      for (const { kind, value } of reply.messages) {
        if (kind === 'answer') await pc.setRemoteDescription({ type: 'answer', sdp: value });
        else await pc.addIceCandidate({ candidate: value, sdpMLineIndex: 0 });
      }
      setTimeout(poll, 50);
    };
    void poll();
  }, { host, lease });
}
