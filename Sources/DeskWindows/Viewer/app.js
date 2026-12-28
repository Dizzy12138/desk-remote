// Page of the Windows remote desktop window (RtcViewer.cs). The app signs requests itself: this page never sees a key.
import { Panel } from '/panel.js';

const host = window.chrome.webview;
const session = await (await fetch('/session.json')).json();

async function api(path, method, body) {
  const response = await fetch(path, { method, headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) });
  const payload = await response.json().catch(() => ({}));
  if (!response.ok) throw Object.assign(new Error(payload.message || '管理服务暂时不可用。'), { status: response.status });
  return payload;
}

const panel = new Panel(document.getElementById('viewer'));
panel.show({ api, ...session, onEnd: message => host.postMessage({ kind: 'end', message }) });
// The app asks before it closes the window, so that held keys are released on the other computer.
document.getElementById('viewer-video').addEventListener('playing', () => host.postMessage({ kind: 'picture' }), { once: true });
host.addEventListener('message', event => { if (event.data === 'close') panel.close(); });
