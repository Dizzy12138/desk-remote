const byID = id => document.getElementById(id);
let adminKey = '';
let busy = false;
let registrations = [];
const approvals = new Map();

function node(tag, text, className) {
  const element = document.createElement(tag);
  if (text !== undefined) element.textContent = text;
  if (className) element.className = className;
  return element;
}

function notify(message) {
  const target = byID('message');
  target.textContent = message ?? '';
  target.hidden = !message;
}

async function request(path, method = 'GET', data) {
  const headers = { authorization: `Bearer ${adminKey}` };
  if (data !== undefined) headers['content-type'] = 'application/json';
  const response = await fetch(path, {
    method, headers, body: data === undefined ? undefined : JSON.stringify(data), cache: 'no-store',
  });
  const payload = await response.json();
  if (!response.ok) throw new Error(payload.message ?? '请求失败');
  return payload;
}

async function run(action, trigger) {
  if (busy) return;
  busy = true;
  if (trigger) trigger.disabled = true;
  byID('sign-out').disabled = true;
  notify(null);
  try {
    await action();
  } catch (error) {
    notify(error.message);
  } finally {
    if (trigger) trigger.disabled = false;
    byID('sign-out').disabled = false;
    busy = false;
  }
}

function setSignedIn(value) {
  byID('sign-in').hidden = value;
  byID('navigation').hidden = !value;
  byID('sign-out').hidden = !value;
  byID('console').hidden = !value;
}

const displayDate = timestamp => timestamp == null ? '—' : new Date(timestamp).toLocaleString('zh-CN', { hour12: false });

function deviceStatus(device) {
  if (device.disabled) return ['已暂停', 'warning'];
  if (device.lastSeen == null) return [device.statusDetail ?? '已注册', ''];
  if (device.status === 'offline') return ['失联', 'warning'];
  if (device.status === 'unavailable' && device.statusDetail) return [device.statusDetail, 'warning'];
  if (!device.address) return ['等待组网', 'warning'];
  if (device.status === 'unavailable') return ['串流不可用', 'warning'];
  return ['可接收连接', 'ready'];
}

function action(text, onClick) {
  const button = node('button', text, 'quiet');
  button.type = 'button';
  button.addEventListener('click', () => run(onClick, button));
  return button;
}

let displayedDevice = null;
let passwordDialogVersion = 0;
const passwordDialog = byID('device-details');

function clearConnectionPassword() {
  byID('connection-password').value = '';
  byID('connection-password-result').hidden = true;
  passwordMessage('');
}

function passwordMessage(message) {
  byID('password-message').textContent = message;
  byID('password-message').hidden = !message;
}

function closePasswordView() {
  displayedDevice = null;
  passwordDialogVersion += 1;
  clearConnectionPassword();
}
passwordDialog.querySelector('form').addEventListener('submit', closePasswordView);
passwordDialog.addEventListener('cancel', closePasswordView);
passwordDialog.addEventListener('close', () => {
  if (!passwordDialog.open) closePasswordView();
});

byID('generate-connection-password').addEventListener('click', async event => {
  const button = event.currentTarget;
  const device = displayedDevice;
  const version = passwordDialogVersion;
  if (!device) return;
  button.disabled = true;
  clearConnectionPassword();
  try {
    const { password } = await request(`/v1/admin/devices/${device.id}/connection-password`, 'POST');
    if (version !== passwordDialogVersion || !passwordDialog.open) return;
    byID('connection-password').value = password;
    byID('connection-password-result').hidden = false;
    byID('copy-connection-password').focus();
  } catch (error) {
    if (version === passwordDialogVersion && passwordDialog.open) passwordMessage(error.message);
  } finally {
    button.disabled = false;
  }
});

byID('copy-connection-password').addEventListener('click', async () => {
  const field = byID('connection-password');
  try {
    await navigator.clipboard.writeText(field.value);
    if (passwordDialog.open) passwordMessage('已复制连接密码。');
  } catch {
    field.select();
    passwordMessage('请按 ⌘C 或 Ctrl+C 复制。');
  }
});

function details(device) {
  displayedDevice = device;
  passwordDialogVersion += 1;
  clearConnectionPassword();
  byID('detail-title').textContent = device.name;
  const fields = [
    ['设备码', device.code ?? '—'], ['状态', deviceStatus(device)[0]], ['注册时间', displayDate(device.registeredAt)],
    ['私网地址', device.address ?? '等待组网'], ['最近心跳', displayDate(device.lastSeen)],
  ];
  byID('detail-fields').replaceChildren(...fields.flatMap(([label, value]) => [node('dt', label), node('dd', value)]));
  byID('device-details').showModal();
}

function emptyRow(text, columns) {
  const row = node('tr');
  const cell = node('td', text, 'empty');
  cell.colSpan = columns;
  row.append(cell);
  return row;
}

function renderDevice(device) {
  const row = node('tr');
  const [status, style] = deviceStatus(device);
  const badge = node('td');
  badge.append(node('span', status, `status ${style}`));
  const address = node('td');
  address.append(node('code', device.address ?? '—'));
  const controls = node('td');
  const browse = action('查看', () => details(device));
  const toggle = action(device.disabled ? '启用' : '暂停', async () => {
    await request(`/v1/admin/devices/${device.id}`, 'PATCH', { disabled: !device.disabled });
    await refresh();
  });
  const remove = action('删除', async () => {
    if (!confirm(`删除设备「${device.name}」？该设备需要重新注册才能再次使用，正在进行的连接会立即结束。`)) return;
    await request(`/v1/admin/devices/${device.id}`, 'DELETE');
    await refresh();
    notify(`已删除设备「${device.name}」。`);
  });
  controls.append(browse, ' ', toggle, ' ', remove);
  row.append(node('td', device.name), node('td', device.code ?? '—'), badge, address, node('td', displayDate(device.lastSeen)), controls);
  return row;
}

function renderController(controller, devices) {
  const row = node('tr');
  const assignments = node('td');
  const checks = node('div', undefined, 'assignments');
  const assigned = new Set(controller.deviceIDs);
  for (const device of devices) {
    const label = node('label');
    const checkbox = node('input');
    checkbox.type = 'checkbox';
    checkbox.value = device.id;
    checkbox.checked = assigned.has(device.id);
    label.append(checkbox, device.name);
    checks.append(label);
  }
  assignments.append(devices.length ? checks : node('span', '暂无可分配设备', 'empty'));
  const controls = node('td');
  const save = action('保存', async () => {
    const deviceIDs = [...checks.querySelectorAll('input:checked')].map(check => check.value);
    await request(`/v1/admin/controllers/${controller.id}`, 'PATCH', { deviceIDs });
    notify('设备分配已保存。');
  });
  const toggle = action(controller.disabled ? '启用' : '暂停', async () => {
    await request(`/v1/admin/controllers/${controller.id}`, 'PATCH', { disabled: !controller.disabled });
    await refresh();
  });
  const remove = action('删除', async () => {
    if (!confirm(`删除控制端「${controller.name}」？它的密钥会立即失效。`)) return;
    await request(`/v1/admin/controllers/${controller.id}`, 'DELETE');
    await refresh();
    notify(`已删除控制端「${controller.name}」。`);
  });
  controls.append(save, ' ', toggle, ' ', remove);
  row.append(node('td', controller.disabled ? `${controller.name}（已暂停）` : controller.name), assignments, controls);
  return row;
}

async function refresh() {
  const snapshot = await request('/v1/admin/devices');
  showDevices(snapshot);
  const { devices, controllers } = snapshot;
  byID('controller-rows').replaceChildren(...(controllers.length
    ? controllers.map(controller => renderController(controller, devices))
    : [emptyRow('创建控制端后，可以在这里分配设备。', 3)]));
  await refreshActivity();
}

const sessionMethods = {
  assigned: '已分配', password: '连接密码', assistance: '临时协助', 'external-assistance': '跨组织协助',
};
const endReasons = {
  released: '主动结束', expired: '超时', 'access-revoked': '权限撤销', 'controller-disabled': '控制端暂停',
  'controller-deleted': '控制端删除', 'device-disabled': '设备暂停', 'device-deleted': '设备删除',
  'password-rotated': '密码更换', 'organization-disabled': '组织暂停',
};

async function refreshActivity() {
  const [{ sessions }, { events }] = await Promise.all([
    request('/v1/admin/sessions?limit=50'), request('/v1/admin/audit?limit=50'),
  ]);
  byID('session-rows').replaceChildren(...(sessions.length ? sessions.map(item => {
    const row = node('tr');
    row.append(node('td', displayDate(item.startedAt)), node('td', item.deviceName), node('td', item.controllerName),
      node('td', sessionMethods[item.method] ?? item.method), node('td', item.endedAt == null ? '进行中' : displayDate(item.endedAt)),
      node('td', item.endReason == null ? '—' : endReasons[item.endReason] ?? item.endReason));
    return row;
  }) : [emptyRow('还没有远程会话。', 6)]));
  byID('audit-rows').replaceChildren(...(events.length ? events.map(item => {
    const row = node('tr');
    const target = item.targetType ? `${item.targetType} ${item.targetID ?? ''}`.trim() : '—';
    row.append(node('td', displayDate(item.at)), node('td', item.actorType), node('td', item.action),
      node('td', target), node('td', item.sourceIP ?? '—'));
    return row;
  }) : [emptyRow('还没有审计记录。', 5)]));
}

function showDevices({ devices, invitation, pendingDevices }) {
  registrations = devices;
  const active = devices.filter(device => !device.disabled);
  const ready = active.filter(device => device.status === 'ready').length;
  byID('fleet-total').textContent = devices.length;
  byID('fleet-ready').textContent = ready;
  byID('fleet-attention').textContent = active.length - ready;
  byID('counts').textContent = `待审批 ${pendingDevices} · 未使用配置 ${invitation.pending} · 已过期配置 ${invitation.expired}`;
  renderDeviceList();
}

let updatingDevices = false;
setInterval(async () => {
  const key = adminKey;
  const canRefresh = () => key && key === adminKey && !busy && !document.hidden &&
    !passwordDialog.open && !byID('device-rows').contains(document.activeElement);
  if (updatingDevices || !canRefresh()) return;
  updatingDevices = true;
  try {
    const snapshot = await request('/v1/admin/devices');
    if (canRefresh()) showDevices(snapshot);
  } catch {
    // Keep the last confirmed device list. Manual refresh can show the error.
  } finally {
    updatingDevices = false;
  }
}, 15_000);

function renderDeviceList() {
  const query = byID('device-search').value.trim().toLowerCase();
  const matches = registrations.filter(device => [device.name, device.code ?? '', device.id, device.address ?? '']
    .some(value => value.toLowerCase().includes(query)));
  byID('device-rows').replaceChildren(...(matches.length ? matches.map(renderDevice)
    : [emptyRow(query ? '没有匹配的设备。' : '还没有注册的 Mac。', 6)]));
}

function updateNavigation() {
  const selected = location.hash === '#activity' ? '#activity'
    : location.hash === '#controllers' || location.hash.startsWith('#approve=') ? '#controllers' : '#devices';
  for (const link of byID('navigation').querySelectorAll('a')) {
    link.classList.toggle('active', link.hash === selected);
  }
}

function fillApprovalCode() {
  const match = /^#(device-)?approve=([A-F0-9]{8})$/.exec(location.hash);
  if (!match) return;
  const approval = approvals.get(match[1] ? 'device' : 'controller');
  approval.fill(match[2]);
}

byID('sign-in').addEventListener('submit', event => {
  event.preventDefault();
  const form = event.currentTarget;
  void run(async () => {
    adminKey = byID('admin-key').value.trim();
    try {
      await refresh();
      form.reset();
      setSignedIn(true);
      fillApprovalCode();
    } catch (error) {
      adminKey = '';
      throw error;
    }
  }, event.submitter);
});

byID('sign-out').addEventListener('click', () => {
  if (passwordDialog.open) passwordDialog.close();
  adminKey = '';
  registrations = [];
  byID('device-search').value = '';
  byID('device-rows').replaceChildren();
  byID('controller-rows').replaceChildren();
  byID('session-rows').replaceChildren();
  byID('audit-rows').replaceChildren();
  byID('controller-key').value = '';
  byID('controller-credential').hidden = true;
  byID('create-controller').reset();
  for (const approval of approvals.values()) approval.reset();
  notify(null);
  setSignedIn(false);
  byID('admin-key').focus();
});
byID('device-search').addEventListener('input', renderDeviceList);
window.addEventListener('hashchange', () => {
  updateNavigation();
  if (adminKey) fillApprovalCode();
});
updateNavigation();
byID('refresh').addEventListener('click', event => run(refresh, event.currentTarget));
function downloadProfile(filename, profile) {
  const blob = new Blob([JSON.stringify({ server: location.origin, ...profile }, null, 2)], { type: 'application/json' });
  const url = URL.createObjectURL(blob);
  const link = node('a');
  link.href = url;
  link.download = filename;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

byID('deployment-profile').addEventListener('click', event => run(async () => {
  if (location.protocol !== 'https:' || ['127.0.0.1', 'localhost', '[::1]'].includes(location.hostname)) {
    throw new Error('请从 Windows 可访问的 HTTPS 后台下载配置。当前本机地址无法跨机使用。');
  }
  const profile = await request('/v1/admin/deployments', 'POST', { limit: 2 });
  downloadProfile('Desk Remote Deployment.json', { ...profile, deployment: true });
  notify('登记配置已下载，有效期 24 小时，最多登记两台设备。');
}, event.currentTarget));

byID('invite').addEventListener('click', event => run(async () => {
  downloadProfile('Desk Enrollment.json', await request('/v1/invitations', 'POST'));
  await refresh();
  notify('注册配置已下载。有效期一小时，可注册一台 Mac。');
}, event.currentTarget));

function bindApproval(kind, label, success) {
  const form = byID(`${kind}-approval-form`);
  const input = byID(`${kind}-approval-code`);
  const detail = byID(`${kind}-approval-details`);
  const value = () => input.value.trim().toUpperCase();
  const url = `/v1/admin/${kind}-requests`;
  let inspectedCode = null;
  const clear = () => {
    inspectedCode = null;
    detail.hidden = true;
  };
  const reset = () => {
    form.reset();
    clear();
  };
  approvals.set(kind, { reset, fill: code => {
    clear();
    input.value = code;
    input.focus();
  } });
  input.addEventListener('input', clear);
  form.addEventListener('submit', event => {
    event.preventDefault();
    void run(async () => {
      const code = value();
      clear();
      const result = await request(`${url}/inspect`, 'POST', { code });
      if (value() !== code) return;
      if (result.approved) {
        notify(`${label}已批准。`);
        return;
      }
      inspectedCode = code;
      byID(`${kind}-approval-name`).textContent = `${label}：${result.name}${result.id ? ` · ${result.id}` : ''} `;
      detail.hidden = false;
    }, event.submitter);
  });
  byID(`${kind}-approval-button`).addEventListener('click', event => run(async () => {
    if (!inspectedCode) return;
    const result = await request(`${url}/approve`, 'POST', { code: inspectedCode });
    reset();
    await refresh();
    notify(success(result.name));
  }, event.currentTarget));
}

bindApproval('device', '被控 Mac', name => `已批准「${name}」注册。等待本机上线。`);
bindApproval('controller', '控制端', name => `已创建控制端「${name}」。可以为它分配 Mac。`);

byID('create-controller').addEventListener('submit', event => {
  event.preventDefault();
  const form = event.currentTarget;
  void run(async () => {
    const created = await request('/v1/admin/controllers', 'POST', { name: byID('controller-name').value.trim() });
    byID('controller-key').value = created.key;
    byID('controller-credential').hidden = false;
    form.reset();
    await refresh();
    byID('controller-key').select();
  }, event.submitter);
});

byID('copy-key').addEventListener('click', event => run(async () => {
  const field = byID('controller-key');
  field.select();
  if (!navigator.clipboard) {
    notify('密钥已选中，可按快捷键复制。');
    return;
  }
  await navigator.clipboard.writeText(field.value);
  notify('控制端密钥已复制。');
}, event.currentTarget));

byID('close-key').addEventListener('click', () => {
  byID('controller-key').value = '';
  byID('controller-credential').hidden = true;
});
byID('download-controller').addEventListener('click', () => {
  const key = byID('controller-key').value;
  if (key) downloadProfile('Desk Controller.json', { key });
});
