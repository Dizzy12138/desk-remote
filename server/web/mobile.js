const byID = id => document.getElementById(id);
const STORAGE_KEY = 'desk.mobile.controllerKey';
// The single-request upload endpoint accepts at most 500 MB, and the browser holds the whole file in memory to hash it.
const MOBILE_UPLOAD_LIMIT = 500 * 1024 * 1024;

let csrfToken = null;
let controllerKey = sessionStorage.getItem(STORAGE_KEY) || null;
let devices = [];
let activeSession = null;
let renewTimer = null;
let eventAbort = null;
let lastClipboardSeq = 0;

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
  if (body !== undefined && !(body instanceof ArrayBuffer) && !(body instanceof Blob) && !(body instanceof Uint8Array)) {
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

function formatBytes(bytes) {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(2)} MB`;
}

async function sha256Hex(buffer) {
  const digest = await crypto.subtle.digest('SHA-256', buffer);
  return [...new Uint8Array(digest)].map(b => b.toString(16).padStart(2, '0')).join('');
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

async function provisionMobileController() {
  const provisioned = await webApi('/v1/me/mobile-controller', 'POST');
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

function renderActiveSession() {
  const card = byID('mobile-session-card');
  if (!activeSession) {
    card.hidden = true;
    return;
  }
  card.hidden = false;
  const isPending = activeSession.state === 'pending';
  byID('session-title').textContent = isPending
    ? `等待被控端确认 · ${activeSession.deviceName || '远端设备'}`
    : `远控已建立 · ${activeSession.deviceName || '远端设备'}`;
  byID('session-subtitle').textContent = isPending
    ? '请在被控电脑弹窗中点击「允许连接」。'
    : '控制通道已就绪，可切换显示器、同步剪贴板或收发文件。';

  const facts = [
    ['会话状态', isPending ? '等待确认' : '已激活'],
    ['私网地址', activeSession.address || '等待授权后下发'],
    ['配对 PIN', activeSession.pin || '已配对 / 无需 PIN'],
  ];
  byID('session-facts').replaceChildren(...facts.flatMap(([dt, dd]) => [node('dt', dt), node('dd', dd)]));

  const moonlightLink = byID('session-moonlight-link');
  if (!isPending && activeSession.address) {
    moonlightLink.href = `moonlight://${activeSession.address}`;
    moonlightLink.hidden = false;
  } else {
    moonlightLink.hidden = true;
  }

  const displays = Array.isArray(activeSession.displays) ? activeSession.displays : [];
  const displayPanel = byID('session-display-panel');
  const select = byID('mobile-display-select');
  if (!isPending && displays.length > 0) {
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

  const caps = activeSession.capabilities || { clipboard: true, fileTransfer: true, maxFileTransferMb: 50 };
  byID('session-clipboard-panel').hidden = isPending || !caps.clipboard;
  byID('session-files-panel').hidden = isPending || !caps.fileTransfer;
  if (!isPending && caps.fileTransfer) {
    byID('mobile-file-hint').textContent = `组织策略单文件上限 ${caps.maxFileTransferMb} MB，会话结束后中转文件立即销毁。`;
  }
}

async function refreshSessionFiles() {
  if (!activeSession || activeSession.state !== 'active' || !activeSession.capabilities?.fileTransfer) return;
  const { files } = await controllerApi(`/v1/sessions/${activeSession.lease}/files`);
  const list = byID('mobile-file-list');
  if (!files.length) {
    list.replaceChildren(node('li', '当前会话暂无传输文件。', 'hint'));
    return;
  }
  list.replaceChildren(...files.map(file => {
    const item = node('li', null, 'mobile-file-item');
    const info = node('div');
    info.append(
      node('div', file.name),
      node('div', `${file.direction === 'host-to-controller' ? '远端发来' : '我方发送'} · ${formatBytes(file.size)} · SHA-256 ${file.sha256.slice(0, 12)}…`, 'mobile-file-meta'),
    );
    const dl = node('button', '下载', 'secondary');
    dl.type = 'button';
    dl.addEventListener('click', () => void downloadSessionFile(file));
    item.append(info, dl);
    return item;
  }));
}

async function downloadSessionFile(file) {
  if (!activeSession) return;
  try {
    const response = await fetch(`/v1/sessions/${activeSession.lease}/files/${file.id}`, {
      headers: { authorization: `Bearer ${controllerKey}` },
    });
    if (!response.ok) throw new Error(`下载失败（${response.status}）`);
    const blob = await response.blob();
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = url;
    link.download = file.name;
    document.body.append(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(url), 5_000);
  } catch (error) {
    showMessage(error.message);
  }
}

async function pullRemoteClipboard(silent = false) {
  if (!activeSession || activeSession.state !== 'active') return;
  try {
    const res = await controllerApi(`/v1/sessions/${activeSession.lease}/clipboard?after=${lastClipboardSeq}`);
    if (res.unchanged || !res.text) {
      if (!silent) showMessage('远端剪贴板暂无新内容。');
      return;
    }
    lastClipboardSeq = res.sequence;
    byID('mobile-clipboard-text').value = res.text;
    if (!silent || res.direction === 'host-to-controller') {
      showMessage('已同步远端发来的最新剪贴板文本。');
    }
  } catch (error) {
    if (!silent) showMessage(error.message);
  }
}

function endActiveSession(message) {
  stopSessionWatchers();
  activeSession = null;
  renderActiveSession();
  if (message) showMessage(message);
}

async function applySessionState(latest) {
  if (!activeSession || latest?.lease !== activeSession.lease) return;
  const becameActive = activeSession.state === 'pending' && latest.state === 'active';
  activeSession = { ...activeSession, ...latest };
  renderActiveSession();
  if (becameActive) {
    showMessage('对方已允许连接，远控会话已激活。');
    await refreshSessionFiles().catch(() => {});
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
 *   event: update   data: { type: 'clipboard-updated' | 'file-transferred', direction, ... }
 *   event: ended    data: { lease, code, status, message }  (the stream closes afterwards)
 */
async function handleSessionEvent(leaseId, name, payload) {
  if (!activeSession || activeSession.lease !== leaseId) return;
  if (name === 'session') {
    await applySessionState(payload);
  } else if (name === 'ended') {
    endActiveSession(payload?.message || '远控会话已结束。');
  } else if (name === 'update') {
    if (payload?.type === 'clipboard-updated' && payload.direction === 'host-to-controller') {
      await pullRemoteClipboard(true);
    } else if (payload?.type === 'file-transferred') {
      await refreshSessionFiles().catch(() => {});
      if (payload.direction === 'host-to-controller') {
        showMessage(`收到远端发来的文件：${payload.name}`);
      }
    }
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
  lastClipboardSeq = 0;
  activeSession = { ...sessionPayload, deviceName };
  renderActiveSession();
  if (activeSession.state === 'active' && activeSession.capabilities?.fileTransfer) {
    void refreshSessionFiles();
  }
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

function refuseSecondSession() {
  if (!activeSession) return false;
  showMessage('当前已有进行中的远控会话，请先断开后再连接其他设备。');
  return true;
}

async function connectAssignedDevice(device) {
  showMessage('');
  if (refuseSecondSession()) return;
  try {
    const started = await controllerApi(`/v1/devices/${device.id}/session`, 'POST', { displayIndex: 0 });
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
    const code = byID('mobile-code').value.replace(/\s+/g, '');
    const password = byID('mobile-conn-password').value.trim();
    const started = await controllerApi('/v1/direct-session', 'POST', { code, password, displayIndex: 0 });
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
byID('session-moonlight-link').addEventListener('click', () => {
  if (!activeSession || activeSession.state !== 'active') return;
  void controllerApi(`/v1/sessions/${activeSession.lease}`, 'PATCH', { holdSeconds: 600 }).catch(() => {});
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

byID('clipboard-push').addEventListener('click', async () => {
  if (!activeSession) return;
  const text = byID('mobile-clipboard-text').value;
  if (!text) {
    showMessage('请先输入或粘贴要发送的文本。');
    return;
  }
  try {
    const res = await controllerApi(`/v1/sessions/${activeSession.lease}/clipboard`, 'POST', { text });
    lastClipboardSeq = res.sequence;
    showMessage('已发送到远端剪贴板。');
  } catch (error) {
    showMessage(error.message);
  }
});

byID('clipboard-pull').addEventListener('click', () => void pullRemoteClipboard(false));

byID('file-upload-btn').addEventListener('click', async () => {
  if (!activeSession) return;
  const input = byID('mobile-file-input');
  const file = input.files?.[0];
  if (!file) {
    showMessage('请先选择要发送的文件。');
    return;
  }
  const limitMb = activeSession.capabilities?.maxFileTransferMb ?? 50;
  if (file.size > limitMb * 1024 * 1024) {
    showMessage(`文件超过组织策略单文件上限（${limitMb} MB）。`);
    return;
  }
  if (file.size > MOBILE_UPLOAD_LIMIT) {
    showMessage('移动网页端单个文件最多 500 MB，更大的文件请使用桌面客户端（支持断点续传）。');
    return;
  }
  const btn = byID('file-upload-btn');
  btn.disabled = true;
  showMessage('');
  try {
    const buffer = await file.arrayBuffer();
    const digest = await sha256Hex(buffer);
    await controllerApi(`/v1/sessions/${activeSession.lease}/files`, 'POST', buffer, {
      'content-type': 'application/octet-stream',
      'x-desk-file-name': encodeURIComponent(file.name),
      'x-desk-sha256': digest,
    });
    input.value = '';
    await refreshSessionFiles();
    showMessage(`文件「${file.name}」已通过 SHA-256 校验并发送成功。`);
  } catch (error) {
    showMessage(error.message);
  } finally {
    btn.disabled = false;
  }
});

byID('file-refresh-btn').addEventListener('click', () => void refreshSessionFiles());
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

void bootstrap();
