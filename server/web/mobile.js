import { Viewer, modifiers, qualities, specialKeys } from './viewer.js';

const byID = id => document.getElementById(id);
const webrtcHeader = Object.freeze({ 'x-desk-transport': 'rtc2' });
const STORAGE_KEY = 'desk.mobile.controllerKey';
const INSTALLATION_KEY = 'desk.mobile.installationId';

let csrfToken = null;
let controllerKey = sessionStorage.getItem(STORAGE_KEY) || null;
let devices = [];
let activeSession = null;
let renewTimer = null;
let eventAbort = null;
let viewer = null;

function node(tag, text, className) {
  const el = document.createElement(tag);
  if (text !== undefined && text !== null) el.textContent = String(text);
  if (className) el.className = className;
  return el;
}

function showMessage(text) {
  const box = byID('mobile-message');
  box.textContent = text || '';
  box.hidden = !text;
}

async function webApi(path, method = 'GET', body) {
  const headers = {};
  if (csrfToken && method !== 'GET') headers['x-desk-csrf'] = csrfToken;
  if (body !== undefined) headers['content-type'] = 'application/json';
  const response = await fetch(path, {
    method,
    credentials: 'same-origin',
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const payload = await response.json().catch(() => ({}));
  if (!response.ok) {
    const err = new Error(payload?.message || payload?.error?.message || `请求失败（${response.status}）`);
    err.code = payload?.code || payload?.error?.code;
    err.status = response.status;
    throw err;
  }
  return payload;
}

async function controllerApi(path, method = 'GET', body, extraHeaders = {}, retried = false) {
  if (!controllerKey) throw new Error('移动控制端凭据未就绪，请重新登录');
  const headers = { authorization: `Bearer ${controllerKey}`, ...extraHeaders };
  let payloadBody = body;
  if (body !== undefined) {
    headers['content-type'] = 'application/json';
    payloadBody = JSON.stringify(body);
  }
  const response = await fetch(path, { method, headers, body: payloadBody, cache: 'no-store' });
  const payload = await response.json().catch(() => ({}));
  if (!response.ok) {
    // Signing in on another tab rotates this person's mobile controller key. The controller identity (and therefore
    // any active lease) is unchanged, so re-provision once with the web session and retry.
    if (response.status === 401 && payload?.code === 'CONTROLLER_UNAUTHORIZED' && !retried && csrfToken) {
      controllerKey = null;
      sessionStorage.removeItem(STORAGE_KEY);
      await provisionMobileController();
      return controllerApi(path, method, body, extraHeaders, true);
    }
    const err = new Error(payload?.message || payload?.error?.message || `控制请求失败（${response.status}）`);
    err.code = payload?.code || payload?.error?.code;
    err.status = response.status;
    throw err;
  }
  return payload;
}

async function ensureMobileController() {
  if (controllerKey) {
    try {
      await controllerApi('/v1/devices', 'GET', undefined, {}, true);
      return;
    } catch {
      controllerKey = null;
      sessionStorage.removeItem(STORAGE_KEY);
    }
  }
  await provisionMobileController();
}

// One controller per browser installation, so signing in on a phone app or another browser does not sign this one out.
function installationId() {
  try {
    let id = localStorage.getItem(INSTALLATION_KEY);
    if (!id || !/^[A-Za-z0-9._:-]{8,128}$/.test(id)) {
      id = `pwa-${crypto.randomUUID()}`;
      localStorage.setItem(INSTALLATION_KEY, id);
    }
    return id;
  } catch {
    return null;
  }
}

async function provisionMobileController() {
  const id = installationId();
  const provisioned = await webApi('/v1/me/mobile-controller', 'POST', id ? { installationId: id, deviceName: '浏览器' } : undefined);
  controllerKey = provisioned.key;
  sessionStorage.setItem(STORAGE_KEY, controllerKey);
}

function renderDevices() {
  const list = byID('mobile-device-list');
  if (!devices.length) {
    list.replaceChildren(node('p', '当前账号暂无已授权设备，您仍可在下方使用九位设备码发起连接。', 'empty'));
    return;
  }
  list.replaceChildren(...devices.map(device => {
    const card = node('div', null, 'mobile-device-item');
    const meta = node('div', null, 'mobile-device-meta');
    const title = node('div', device.name, 'mobile-device-title');
    const statusText = device.status === 'ready' ? '在线可连' : (device.statusDetail || '暂不可连');
    const badge = node('span', statusText, `status ${device.status === 'ready' ? 'ready' : 'warning'}`);
    title.append(badge);
    if (device.unattended) {
      title.append(node('span', '无人值守', 'mobile-pill'));
    }
    if (Array.isArray(device.displays) && device.displays.length > 1) {
      title.append(node('span', `${device.displays.length} 屏`, 'mobile-pill'));
    }
    const sub = node('span', `设备码 ${device.code || '—'}${device.occupied ? ' · 正在被远控' : ''}`, 'hint');
    meta.append(title, sub);

    const btn = node('button', '连接', 'primary');
    btn.type = 'button';
    btn.disabled = device.status !== 'ready';
    btn.addEventListener('click', () => void connectAssignedDevice(device));
    card.append(meta, btn);
    return card;
  }));
}

async function loadDevices() {
  const res = await controllerApi('/v1/devices');
  devices = Array.isArray(res) ? res : (res.devices || []);
  renderDevices();
}

function stopSessionWatchers() {
  if (renewTimer) {
    clearInterval(renewTimer);
    renewTimer = null;
  }
  if (eventAbort) {
    eventAbort.abort();
    eventAbort = null;
  }
}

function allowsDirectStream(session) {
  return session?.state === 'active' && session.address &&
    session.capabilities?.directOnly === true && session.capabilities.relayAllowed === false &&
    session.stream?.directOnly === true && session.streamPath !== 'relay';
}

function renderActiveSession() {
  const card = byID('mobile-session-card');
  if (!activeSession || (isWebRTC(activeSession) && activeSession.state === 'active')) {
    card.hidden = true;
    return;
  }
  card.hidden = false;
  const isPending = activeSession.state === 'pending';
  byID('session-title').textContent = isPending
    ? `等待被控端确认 · ${activeSession.deviceName || '远端设备'}`
    : `会话已授权 · ${activeSession.deviceName || '远端设备'}`;
  byID('session-subtitle').textContent = isPending
    ? '请在被控电脑弹窗中点击「允许连接」。'
    : allowsDirectStream(activeSession)
      ? '仅支持设备直连。网页无法确认直连状态，请在 Moonlight 中检查画面。'
      : '无法确认仅直连策略，暂时无法启动串流。请检查组网状态并更新客户端。';

  // A 2.0 host needs no address, pairing PIN or player app.
  const facts = isWebRTC(activeSession) ? [] : [
    ['会话状态', isPending ? '等待确认' : '已激活'],
    ['私网地址', activeSession.address || '等待授权后下发'],
    ['配对 PIN', activeSession.pin || '暂无'],
  ];
  byID('session-facts').replaceChildren(...facts.flatMap(([dt, dd]) => [node('dt', dt), node('dd', dd)]));

  const moonlightLink = byID('session-moonlight-link');
  if (allowsDirectStream(activeSession)) {
    moonlightLink.href = `moonlight://${activeSession.address}`;
    moonlightLink.hidden = false;
  } else {
    moonlightLink.hidden = true;
    moonlightLink.removeAttribute('href');
  }

  const displays = Array.isArray(activeSession.displays) ? activeSession.displays : [];
  const displayPanel = byID('session-display-panel');
  const select = byID('mobile-display-select');
  if (!isPending && !isWebRTC(activeSession) && displays.length > 0) {
    select.replaceChildren(...displays.map(d => {
      const opt = node('option', `${d.name || `显示器 ${d.index + 1}`} (${d.width}×${d.height}${d.primary ? ' · 主屏' : ''})`);
      opt.value = String(d.index);
      opt.selected = d.index === (activeSession.displayIndex ?? 0);
      return opt;
    }));
    displayPanel.hidden = false;
  } else {
    displayPanel.hidden = true;
  }
}

function endActiveSession(message) {
  stopSessionWatchers();
  activeSession = null;
  viewer?.close();
  renderActiveSession();
  if (message) showMessage(message);
}

async function applySessionState(latest) {
  if (!activeSession || latest?.lease !== activeSession.lease) return;
  const becameActive = activeSession.state === 'pending' && latest.state === 'active';
  activeSession = { ...activeSession, ...latest };
  renderActiveSession();
  if (becameActive) {
    showMessage(isWebRTC(activeSession) ? '' : '对方已允许连接。');
    openViewer();
  }
}

async function syncSessionState() {
  if (!activeSession) return;
  const lease = activeSession.lease;
  try {
    await applySessionState(await controllerApi(`/v1/sessions/${lease}`));
  } catch (error) {
    // Only a definite answer from the server ends the session here; a network blip keeps it for the next poll.
    if (activeSession?.lease === lease && error.status >= 400 && error.status < 500) endActiveSession(error.message);
  }
}

/**
 * Server-sent events from GET /v1/controller/events (see server/src/routes/events.mjs):
 *   event: session  data: the full session (same shape as GET /v1/sessions/:id)
 *   event: ended    data: { lease, code, status, message }  (the stream closes afterwards)
 */
async function handleSessionEvent(leaseId, name, payload) {
  if (!activeSession || activeSession.lease !== leaseId) return;
  if (name === 'session') {
    await applySessionState(payload);
  } else if (name === 'ended') {
    endActiveSession(payload?.message || '远控会话已结束。');
  }
}

async function watchSessionEvents(leaseId) {
  if (eventAbort) eventAbort.abort();
  const controller = new AbortController();
  eventAbort = controller;
  try {
    const response = await fetch(`/v1/controller/events?lease=${encodeURIComponent(leaseId)}`, {
      headers: { authorization: `Bearer ${controllerKey}` },
      signal: controller.signal,
      cache: 'no-store',
    });
    if (!response.ok || !response.body) return;
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    while (!controller.signal.aborted) {
      const { value, done } = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, { stream: true }).replace(/\r\n/g, '\n');
      let idx;
      while ((idx = buffer.indexOf('\n\n')) !== -1) {
        const block = buffer.slice(0, idx);
        buffer = buffer.slice(idx + 2);
        let name = 'message';
        const data = [];
        for (const line of block.split('\n')) {
          if (line.startsWith('event:')) name = line.slice(6).trim();
          else if (line.startsWith('data:')) data.push(line.slice(5).trimStart());
        }
        if (!data.length) continue; // comments / keep-alives
        let payload;
        try {
          payload = JSON.parse(data.join('\n'));
        } catch {
          continue;
        }
        await handleSessionEvent(leaseId, name, payload);
      }
    }
  } catch {
    // Fallback periodic lease renewal / sync handles transient disconnects.
  }
}

function beginSessionLifecycle(sessionPayload, deviceName) {
  stopSessionWatchers();
  activeSession = { ...sessionPayload, deviceName };
  renderActiveSession();
  openViewer();
  void watchSessionEvents(activeSession.lease);
  renewTimer = setInterval(async () => {
    if (!activeSession) return;
    if (activeSession.state === 'pending') {
      await syncSessionState();
    } else {
      const lease = activeSession.lease;
      try {
        await controllerApi(`/v1/sessions/${lease}`, 'PATCH');
      } catch (error) {
        // A failed renewal on a flaky mobile network is retried on the next tick; 4xx means the lease is gone.
        if (activeSession?.lease === lease && error.status >= 400 && error.status < 500) endActiveSession(error.message);
      }
    }
  }, 12_000);
}

function isWebRTC(session) {
  return session?.rtc === true || session?.capabilities?.rtc === true;
}

function describeControl() {
  const allowed = viewer?.controlled === true;
  const pill = byID('viewer-control');
  pill.textContent = allowed ? '可控制' : '仅观看';
  pill.classList.toggle('allowed', allowed);
  byID('viewer-keyboard').disabled = !allowed;
  if (!allowed) toggleKeyboard(false);
  const touch = matchMedia('(pointer: coarse)').matches;
  byID('viewer-hint').textContent = !viewer?.pictured ? '' : !allowed
    ? '需要键鼠控制时，请在被控 Mac 的菜单栏点「正在共享屏幕」→「允许键鼠控制」。'
    : touch ? '轻点为单击，长按为右键，双指滑动为滚动，双击后按住可拖动。' : '';
}

function toggleKeyboard(open) {
  byID('viewer-keys').hidden = !open;
  byID('viewer-keyboard').setAttribute('aria-pressed', String(open));
  if (open) byID('viewer-text').focus();
  for (const button of document.querySelectorAll('[data-modifier]')) button.setAttribute('aria-pressed', 'false');
}

/** Opens the picture for an approved 2.0 session. Called from every path that can make a session active. */
function openViewer() {
  if (viewer || !isWebRTC(activeSession) || activeSession.state !== 'active') return;
  const { lease, deviceName, stun } = activeSession;
  byID('viewer-name').textContent = deviceName || '远端设备';
  byID('viewer-sound').setAttribute('aria-pressed', 'false');
  byID('viewer').hidden = false;
  const current = new Viewer({
    video: byID('viewer-video'), api: controllerApi, lease, stun,
    onStatus: text => { byID('viewer-status').textContent = text; },
    onControl: allowed => {
      describeControl();
      if (allowed) byID('viewer-video').focus();
    },
    onPicture: describeControl,
    onEnd: message => {
      viewer = null;
      byID('viewer').hidden = true;
      if (document.fullscreenElement) void document.exitFullscreen().catch(() => {});
      // The connection failed or was closed here, so give the device back instead of waiting for the lease to lapse.
      if (activeSession?.lease === lease) {
        endActiveSession(message);
        void controllerApi(`/v1/sessions/${lease}`, 'DELETE').catch(() => {});
      }
    },
  });
  viewer = current;
  current.quality = Number(byID('viewer-quality').value);
  describeControl();
  void current.run();
}

function refuseSecondSession() {
  if (!activeSession) return false;
  showMessage('当前已有进行中的远控会话，请先断开后再连接其他设备。');
  return true;
}

async function connectAssignedDevice(device) {
  showMessage('');
  if (refuseSecondSession()) return;
  try {
    const started = await controllerApi(`/v1/devices/${device.id}/session`, 'POST', { displayIndex: 0 },
      device.rtc ? webrtcHeader : {});
    beginSessionLifecycle(started, device.name);
  } catch (error) {
    showMessage(error.message);
  }
}

byID('mobile-code-form').addEventListener('submit', async event => {
  event.preventDefault();
  showMessage('');
  if (refuseSecondSession()) return;
  const submit = event.submitter;
  if (submit) submit.disabled = true;
  try {
    const code = byID('mobile-code').value.replace(/\D+/g, '');
    const password = byID('mobile-conn-password').value.trim();
    const target = { code, password, displayIndex: 0 };
    // Only the server knows the host's version. A mismatch is reported before a one-time password is used up.
    const started = await controllerApi('/v1/direct-session', 'POST', target, webrtcHeader).catch(error => {
      if (error.code !== 'TRANSPORT_MISMATCH') throw error;
      return controllerApi('/v1/direct-session', 'POST', target);
    });
    byID('mobile-conn-password').value = '';
    beginSessionLifecycle(started, `设备 ${code}`);
  } catch (error) {
    showMessage(error.message);
  } finally {
    if (submit) submit.disabled = false;
  }
});

// Mobile browsers suspend the page once Moonlight takes the foreground, which stops the 12-second renewal.
// Ask the server to hold the lease for up to 10 minutes first (docs/session-controls-api.md).
byID('session-moonlight-link').addEventListener('click', async event => {
  event.preventDefault();
  if (!allowsDirectStream(activeSession)) return;
  const { lease, address } = activeSession;
  try {
    await controllerApi(`/v1/sessions/${lease}`, 'PATCH', { holdSeconds: 600 });
    if (activeSession?.lease === lease && activeSession.address === address && allowsDirectStream(activeSession)) {
      window.location.href = `moonlight://${address}`;
    }
  } catch (error) {
    if (activeSession?.lease === lease) showMessage(error.message);
  }
});

// Returning from Moonlight: the suspended page has usually lost its event stream, so resync and reconnect it.
document.addEventListener('visibilitychange', () => {
  if (document.hidden || !activeSession) return;
  void syncSessionState();
  void watchSessionEvents(activeSession.lease);
});

byID('session-disconnect').addEventListener('click', async () => {
  if (!activeSession) return;
  const lease = activeSession.lease;
  endActiveSession();
  try {
    await controllerApi(`/v1/sessions/${lease}`, 'DELETE');
    showMessage('已断开远控连接。');
  } catch (error) {
    showMessage(error.message);
  }
});

byID('mobile-display-select').addEventListener('change', async event => {
  if (!activeSession) return;
  const displayIndex = Number(event.target.value);
  try {
    await controllerApi(`/v1/sessions/${activeSession.lease}/display`, 'PATCH', { displayIndex });
    activeSession.displayIndex = displayIndex;
    showMessage(`已切换至显示器 #${displayIndex + 1}。`);
  } catch (error) {
    showMessage(error.message);
  }
});

byID('mobile-refresh-devices').addEventListener('click', () => void loadDevices().catch(e => showMessage(e.message)));

byID('mobile-sign-in').addEventListener('submit', async event => {
  event.preventDefault();
  showMessage('');
  try {
    const body = {
      account: byID('mobile-email').value.trim(),
      password: byID('mobile-password').value,
    };
    const organization = byID('mobile-org').value.trim().toLowerCase();
    if (organization) body.organization = organization;
    const totp = byID('mobile-totp').value.trim();
    if (totp) body.totp = totp;
    await webApi('/v1/auth/direct/login', 'POST', body);
    byID('mobile-password').value = '';
    byID('mobile-totp').value = '';
    await bootstrap();
  } catch (error) {
    if (error.code === 'TOTP_REQUIRED') {
      byID('mobile-totp-field').hidden = false;
      byID('mobile-totp').focus();
    } else if (error.code === 'MULTIPLE_ORGANIZATIONS') {
      byID('mobile-org-details').open = true;
      byID('mobile-org').focus();
    }
    showMessage(error.message);
  }
});

byID('mobile-sign-out').addEventListener('click', async () => {
  stopSessionWatchers();
  if (activeSession) {
    await controllerApi(`/v1/sessions/${activeSession.lease}`, 'DELETE').catch(() => {});
    activeSession = null;
  }
  await webApi('/v1/auth/logout', 'POST').catch(() => {});
  controllerKey = null;
  csrfToken = null;
  sessionStorage.removeItem(STORAGE_KEY);
  await bootstrap();
});

async function resolveTenantSlug() {
  try {
    const resolved = await webApi('/v1/public/org-resolve');
    if (resolved?.organization?.slug) {
      byID('mobile-org').value = resolved.organization.slug;
      byID('mobile-org-hint').textContent = `已识别专属组织：${resolved.organization.name}`;
      byID('mobile-org-hint').hidden = false;
    }
  } catch {
    // Ignore when accessed on shared domain without tenant subdomain.
  }
}

async function bootstrap() {
  let session = null;
  try {
    session = await webApi('/v1/auth/session');
  } catch (error) {
    if (error.status !== 401) showMessage(error.message);
  }
  if (!session?.user) {
    byID('mobile-workspace').hidden = true;
    byID('mobile-user-box').hidden = true;
    byID('mobile-login-wrap').hidden = false;
    await resolveTenantSlug();
    return;
  }
  try {
    csrfToken = session.csrf;
    byID('mobile-identity').textContent = `${session.user.name || session.user.email} · ${session.organization.name}`;
    byID('mobile-user-box').hidden = false;
    byID('mobile-login-wrap').hidden = true;
    byID('mobile-workspace').hidden = false;
    await ensureMobileController();
    await loadDevices();
    renderActiveSession();
  } catch (error) {
    showMessage(error.message);
  }
}

byID('viewer-quality').replaceChildren(...qualities.map((title, index) => {
  const option = node('option', title);
  option.value = String(index);
  return option;
}));
byID('viewer-quality').addEventListener('change', event => viewer?.setQuality(Number(event.target.value)));
byID('viewer-close').addEventListener('click', () => viewer?.close('已断开远控连接。'));
byID('viewer-sound').addEventListener('click', async event => {
  const button = event.currentTarget;
  const enabled = button.getAttribute('aria-pressed') !== 'true';
  try {
    await viewer?.setSound(enabled);
    button.setAttribute('aria-pressed', String(enabled));
    byID('viewer-hint').textContent = enabled ? '没有声音时，请在被控 Mac 的共享菜单中打开「共享系统声音」。' : '';
  } catch {
    byID('viewer-hint').textContent = '当前浏览器无法播放远程声音。';
  }
});
byID('viewer-fullscreen').hidden = !document.fullscreenEnabled;
byID('viewer-fullscreen').addEventListener('click', async () => {
  if (document.fullscreenElement) return document.exitFullscreen();
  await byID('viewer').requestFullscreen();
  // Lets Esc and system shortcuts reach the remote computer where the browser supports it.
  await navigator.keyboard?.lock?.().catch(() => {});
  byID('viewer-video').focus();
});
byID('viewer-keyboard').addEventListener('click', () => toggleKeyboard(byID('viewer-keys').hidden));

function heldModifiers() {
  let flags = 0;
  for (const button of document.querySelectorAll('[data-modifier][aria-pressed=true]')) {
    flags |= modifiers[button.dataset.modifier];
    button.setAttribute('aria-pressed', 'false');
  }
  return flags;
}
// Keep the phone keyboard open while its helper keys are used.
byID('viewer-keys').addEventListener('pointerdown', event => {
  if (event.target.closest('button')) event.preventDefault();
});
byID('viewer-keys').addEventListener('click', event => {
  const { modifier, key } = event.target.closest('button')?.dataset ?? {};
  if (modifier) event.target.setAttribute('aria-pressed', String(event.target.getAttribute('aria-pressed') !== 'true'));
  if (key) viewer?.tapKey(specialKeys[key], heldModifiers());
});
const typed = byID('viewer-text');
function sendTyped() {
  const text = typed.value;
  typed.value = '';
  if (text && viewer && !viewer.type(text, heldModifiers())) {
    byID('viewer-hint').textContent = '网页键盘暂时只能发送英文、数字和符号。输入中文请使用远程电脑上的输入法。';
  }
}
typed.addEventListener('input', event => { if (!event.isComposing) sendTyped(); });
typed.addEventListener('compositionend', sendTyped);
typed.addEventListener('keydown', event => {
  if (event.isComposing) return;
  const key = { Enter: 'enter', Backspace: 'backspace', Tab: 'tab', Escape: 'escape' }[event.key] ??
    (event.key.startsWith('Arrow') ? event.key.slice(5).toLowerCase() : null);
  if (!key || (key === 'backspace' && typed.value)) return;
  event.preventDefault();
  viewer?.tapKey(specialKeys[key], heldModifiers());
});

// Give the device back at once when the page is closed, instead of leaving it occupied until the lease lapses.
window.addEventListener('pagehide', () => {
  if (!viewer || !activeSession) return;
  void fetch(`/v1/sessions/${activeSession.lease}`, {
    method: 'DELETE', keepalive: true, headers: { authorization: `Bearer ${controllerKey}` },
  });
});

// A link or QR code such as /mobile#code=123456789 fills in the device code. Passwords are never read from a link.
const linkedCode = /^#code=([1-9]\d{8})$/.exec(location.hash)?.[1];
if (linkedCode) byID('mobile-code').value = linkedCode.replace(/(\d{3})(?=\d)/g, '$1 ');

void bootstrap();
