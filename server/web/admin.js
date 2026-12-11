const byID = id => document.getElementById(id);
let mode = null; // null (signed out) | 'key' | 'account'
let adminKey = '';
let isPlatformAdmin = false;
let csrf = '';
let session = null;
let generation = 0;
let busy = false;
let registrations = [];
const approvals = new Map();
const data = { devices: [], controllers: [], users: [], deviceGroups: [], userGroups: [], grants: [] };

const roleNames = { owner: '所有者', admin: '管理员', operator: '运维员', auditor: '审计员', member: '成员' };
const assignableRoles = ['member', 'auditor', 'operator', 'admin', 'owner'];
const permissions = {
  read: ['owner', 'admin', 'operator', 'auditor'],
  manage: ['owner', 'admin', 'operator'],
  users: ['owner', 'admin'],
  settings: ['owner', 'admin'],
  sso: ['owner'],
};
const role = () => mode === 'key' ? 'owner' : session?.user?.role ?? null;
const can = permission => Boolean(mode && permissions[permission]?.includes(role()));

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
  const headers = {};
  if (mode === 'key') headers.authorization = `Bearer ${adminKey}`;
  else if (method !== 'GET' && csrf) headers['x-desk-csrf'] = csrf;
  if (data !== undefined) headers['content-type'] = 'application/json';
  const response = await fetch(path, {
    method, headers, body: data === undefined ? undefined : JSON.stringify(data), cache: 'no-store', credentials: 'same-origin',
  });
  let payload = null;
  try {
    payload = await response.json();
  } catch {
    payload = null;
  }
  if (!response.ok) {
    const error = new Error(payload?.message ?? '请求失败');
    error.code = payload?.code;
    error.status = response.status;
    if (mode === 'account' && response.status === 401 && ['SESSION_EXPIRED', 'SIGN_IN_REQUIRED'].includes(error.code)) {
      resetConsole();
      showSignIn();
    }
    throw error;
  }
  return payload ?? {};
}

async function downloadEndpoint(path, fallbackFilename) {
  const headers = {};
  if (mode === 'key') headers.authorization = `Bearer ${adminKey}`;
  const response = await fetch(path, { headers, cache: 'no-store', credentials: 'same-origin' });
  if (!response.ok) {
    let payload = null;
    try { payload = await response.json(); } catch { payload = null; }
    throw new Error(payload?.message ?? '导出失败');
  }
  const blob = await response.blob();
  const disposition = response.headers.get('content-disposition') ?? '';
  const match = /filename="([^"]+)"/.exec(disposition);
  const filename = match?.[1] ?? fallbackFilename;
  const url = URL.createObjectURL(blob);
  const link = node('a');
  link.href = url;
  link.download = filename;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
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

async function copyField(field, success) {
  field.select();
  if (!navigator.clipboard) {
    notify('已选中，可按快捷键复制。');
    return;
  }
  try {
    await navigator.clipboard.writeText(field.value);
    notify(success);
  } catch {
    notify('请按 ⌘C 或 Ctrl+C 复制。');
  }
}

// ---- Screens ----

function showOnly(id) {
  for (const screen of ['sign-in-view', 'setup-view', 'enroll-view', 'console']) byID(screen).hidden = screen !== id;
  const inConsole = id === 'console' || id === 'enroll-view';
  byID('user-box').hidden = !inConsole;
  byID('navigation').hidden = id !== 'console';
}

function setAuthTab(tab) {
  const isRegister = tab === 'register';
  byID('tab-login').classList.toggle('active', !isRegister);
  byID('tab-login').setAttribute('aria-selected', String(!isRegister));
  byID('tab-register').classList.toggle('active', isRegister);
  byID('tab-register').setAttribute('aria-selected', String(isRegister));
  byID('sign-in').hidden = isRegister;
  byID('direct-register-form').hidden = !isRegister;
  notify(null);
}

function showSignIn() {
  showOnly('sign-in-view');
  const org = byID('login-org');
  const urlOrg = new URLSearchParams(location.search).get('org');
  if (!org.value && urlOrg) {
    org.value = urlOrg;
    byID('login-org-box').open = true;
  }
  checkOrganization();
  if (!byID('direct-register-form').hidden) {
    byID('direct-reg-account').focus();
  } else {
    (byID('login-email').value ? byID('login-password') : byID('login-email')).focus();
  }
}

function showIdentity() {
  if (mode === 'key') {
    byID('identity').textContent = isPlatformAdmin ? '平台超级管理员' : '组织 API 密钥';
    return;
  }
  const { user, organization } = session;
  const label = user.name || user.phone || user.email || '用户';
  byID('identity').textContent = `${organization.name} · ${label}（${roleNames[user.role] ?? user.role}）`;
}

function applyPermissions() {
  const manage = can('manage');
  for (const id of ['invite', 'deployment-profile', 'open-enrollment', 'device-approval-form', 'create-controller', 'controller-approval-form',
    'create-grant', 'create-device-group', 'create-user-group', 'password-hint']) {
    byID(id).hidden = !manage;
  }
  if (!manage) {
    byID('device-approval-details').hidden = true;
    byID('controller-approval-details').hidden = true;
  }
  byID('invite-user').hidden = !can('users');
  byID('org-fields').disabled = !can('settings');
  byID('billing-fields').disabled = !can('sso');
  byID('sso-fields').disabled = !can('sso');
  byID('sso-save').hidden = !can('sso');
  byID('sso-delete').hidden = !can('sso');
  byID('sso-readonly').hidden = can('sso');
  byID('approve-shared').hidden = !manage;
  const roles = assignableRoles.filter(item => item !== 'owner' || role() === 'owner');
  byID('invite-role').replaceChildren(...roles.map(item => option(item, roleNames[item])));
  byID('invite-role').value = 'member';
  for (const link of byID('navigation').querySelectorAll('a')) link.hidden = !viewAllowed(link.dataset.view);
}

async function loadSession() {
  session = await request('/v1/auth/session');
  csrf = session.csrf;
  mode = 'account';
  isPlatformAdmin = false;
}

async function enterConsole() {
  generation += 1;
  notify(null);
  showIdentity();
  if (mode === 'account' && session.restricted) {
    showOnly('enroll-view');
    byID('enroll-slot').replaceChildren(totpEnrollment(async () => {
      await loadSession();
      await enterConsole();
      notify('两步验证已启用。');
    }));
    return;
  }
  applyPermissions();
  await refresh();
  applyPermissions();
  showIdentity();
  showOnly('console');
  await route();
}

function resetConsole() {
  generation += 1;
  if (passwordDialog.open) passwordDialog.close();
  if (byID('enrollment-dialog').open) byID('enrollment-dialog').close();
  mode = null;
  adminKey = '';
  isPlatformAdmin = false;
  csrf = '';
  session = null;
  registrations = [];
  Object.assign(data, { devices: [], controllers: [], users: [], deviceGroups: [], userGroups: [], grants: [] });
  byID('device-search').value = '';
  byID('billing-banner').hidden = true;
  byID('platform-created-box').hidden = true;
  for (const id of ['device-rows', 'controller-rows', 'session-rows', 'audit-rows', 'user-rows', 'grant-rows', 'device-group-rows',
    'user-group-rows', 'my-controller-rows', 'my-device-rows', 'profile-fields', 'account-totp', 'enroll-slot', 'platform-org-rows']) {
    byID(id).replaceChildren();
  }
  byID('controller-key').value = '';
  byID('controller-credential').hidden = true;
  closeSetupLink();
  for (const id of ['create-controller', 'invite-user', 'create-device-group', 'create-user-group', 'password-form', 'approve-form', 'platform-create-org']) {
    byID(id).reset();
  }
  byID('approve-details').hidden = true;
  byID('sso-client-secret').value = '';
  for (const approval of approvals.values()) approval.reset();
  byID('identity').textContent = '';
  notify(null);
}

// ---- Sign-in ----

const loginTotpField = byID('login-totp-field');
function hideLoginTotp() {
  loginTotpField.hidden = true;
  byID('login-totp').required = false;
  byID('login-totp').value = '';
}

byID('tab-login').addEventListener('click', () => {
  setAuthTab('login');
  byID('login-email').focus();
});
byID('tab-register').addEventListener('click', () => {
  setAuthTab('register');
  byID('direct-reg-account').focus();
});

byID('sign-in').addEventListener('submit', event => {
  event.preventDefault();
  void run(async () => {
    const organization = byID('login-org').value.trim().toLowerCase();
    const account = byID('login-email').value.trim();
    const body = { account, password: byID('login-password').value };
    if (organization) body.organization = organization;
    if (!loginTotpField.hidden && byID('login-totp').value.trim()) body.totp = byID('login-totp').value.trim();
    try {
      const result = await request('/v1/auth/direct/login', 'POST', body);
      csrf = result.csrf;
      if (result.organization?.slug) localStorage.setItem('desk.org', result.organization.slug);
    } catch (error) {
      if (error.code === 'TOTP_REQUIRED') {
        loginTotpField.hidden = false;
        byID('login-totp').required = true;
        byID('login-totp').focus();
      } else if (error.code === 'BAD_TOTP') {
        byID('login-totp').select();
      } else if (error.code === 'MULTIPLE_ORGANIZATIONS') {
        byID('login-org-box').open = true;
        byID('login-org').focus();
      } else if (error.code === 'ACCOUNT_NOT_FOUND') {
        byID('direct-reg-account').value = account;
        byID('direct-reg-password').value = body.password;
      }
      throw error;
    }
    byID('login-password').value = '';
    hideLoginTotp();
    await loadSession();
    await enterConsole();
  }, event.submitter);
});

byID('direct-register-form').addEventListener('submit', event => {
  event.preventDefault();
  const form = event.currentTarget;
  void run(async () => {
    const body = {
      account: byID('direct-reg-account').value.trim(),
      password: byID('direct-reg-password').value,
    };
    const name = byID('direct-reg-name').value.trim();
    if (name) body.name = name;
    try {
      const result = await request('/v1/auth/direct/register', 'POST', body);
      csrf = result.csrf;
      form.reset();
      setAuthTab('login');
      await loadSession();
      await enterConsole();
    } catch (error) {
      if (error.code === 'ACCOUNT_EXISTS') {
        byID('login-email').value = body.account;
      }
      throw error;
    }
  }, event.submitter);
});

byID('key-sign-in').addEventListener('submit', event => {
  event.preventDefault();
  const form = event.currentTarget;
  void run(async () => {
    mode = 'key';
    adminKey = byID('admin-key').value.trim();
    try {
      await enterConsole();
      form.reset();
    } catch (error) {
      resetConsole();
      showSignIn();
      throw error;
    }
  }, event.submitter);
});

byID('self-signup-form').addEventListener('submit', event => {
  event.preventDefault();
  const form = event.currentTarget;
  void run(async () => {
    const email = byID('signup-email').value.trim();
    const slug = byID('signup-slug').value.trim().toLowerCase();
    await request('/v1/public/signup', 'POST', {
      organizationName: byID('signup-org-name').value.trim(),
      slug,
      ownerName: byID('signup-owner-name').value.trim(),
      email,
      password: byID('signup-password').value,
    });
    form.reset();
    byID('self-signup-box').open = false;
    setAuthTab('login');
    byID('login-org-box').open = true;
    byID('login-org').value = slug;
    byID('login-email').value = email;
    notify(`验证邮件已发送至 ${email}，请点击邮件中的一次性链接立即开通 14 天企业试用。`);
  }, event.submitter);
});

async function loadPublicContext() {
  try {
    const info = await request('/v1/public/org-resolve');
    byID('self-signup-box').hidden = !info.allowSelfSignup;
    byID('tab-register').hidden = !info.allowSelfSignup;
    const icp = info.compliance?.icpNumber;
    const psb = info.compliance?.psbNumber;
    if (icp) {
      byID('compliance-icp').textContent = icp;
      byID('compliance-icp').hidden = false;
    }
    if (psb) {
      byID('compliance-psb').textContent = psb;
      byID('compliance-psb').hidden = false;
    }
    if (info.organization) {
      byID('login-org-box').open = true;
      byID('login-org').value = info.organization.slug;
      byID('login-org-name').textContent = `组织：${info.organization.name}`;
      byID('login-org-name').hidden = false;
      byID('sso-button').hidden = !info.organization.sso;
      byID('sso-button').dataset.slug = info.organization.slug;
    }
  } catch {
    // Public discovery is non-fatal.
  }
}

let organizationTimer = null;
let organizationLookup = 0;
async function checkOrganization() {
  clearTimeout(organizationTimer);
  const slug = byID('login-org').value.trim().toLowerCase();
  const lookup = ++organizationLookup;
  const nameHint = byID('login-org-name');
  if (!/^[a-z0-9](?:[a-z0-9-]{0,38}[a-z0-9])?$/.test(slug)) {
    byID('sso-button').hidden = true;
    nameHint.hidden = true;
    return;
  }
  try {
    const result = await request(`/v1/auth/organizations/${encodeURIComponent(slug)}`);
    if (lookup !== organizationLookup) return;
    nameHint.textContent = `组织：${result.name}`;
    nameHint.hidden = false;
    byID('sso-button').hidden = !result.sso;
    byID('sso-button').dataset.slug = result.slug;
  } catch {
    if (lookup !== organizationLookup) return;
    byID('sso-button').hidden = true;
    nameHint.hidden = true;
  }
}
byID('login-org').addEventListener('input', () => {
  hideLoginTotp();
  clearTimeout(organizationTimer);
  organizationTimer = setTimeout(checkOrganization, 400);
});
byID('login-org').addEventListener('blur', () => void checkOrganization());
byID('login-email').addEventListener('input', hideLoginTotp);
byID('sso-button').addEventListener('click', event => {
  const slug = event.currentTarget.dataset.slug;
  if (!slug) return;
  localStorage.setItem('desk.org', slug);
  const hash = location.hash.slice(1);
  const back = /^[A-Za-z0-9=_-]{0,64}$/.test(hash) ? hash : '';
  location.href = `/v1/auth/oidc/${encodeURIComponent(slug)}/start?return=${encodeURIComponent(back)}`;
});

byID('sign-out').addEventListener('click', () => {
  const wasAccount = mode === 'account';
  void run(async () => {
    if (wasAccount) {
      try {
        await request('/v1/auth/logout', 'POST');
      } catch {
        // The local session is cleared either way.
      }
    }
    resetConsole();
    showSignIn();
    if (!wasAccount) {
      byID('key-login').open = true;
      byID('admin-key').focus();
    }
  });
});

const ssoErrors = {
  SSO_NOT_INVITED: '你还没有被邀请加入此组织。',
  SSO_DOMAIN_NOT_ALLOWED: '该邮箱域名不允许登录。',
  SSO_STATE_INVALID: '登录已过期，请重试。',
  SSO_EMAIL_MISSING: '身份提供方没有返回已验证的邮箱。',
  SSO_ACCOUNT_MISMATCH: '该邮箱已绑定其他单点登录账号。',
  USER_DISABLED: '账号已暂停。',
  SSO_CANCELLED: '已取消登录。',
};

function clearHash() {
  history.replaceState(null, '', location.pathname + location.search);
}

// ---- Password setup ----

let setupToken = null;
async function startSetup(token) {
  showOnly('setup-view');
  try {
    const info = await request('/v1/auth/setup/inspect', 'POST', { token });
    setupToken = token;
    byID('setup-intro').textContent = `为 ${info.organization.name} 的账号 ${info.email} 设置登录密码。`;
    byID('setup-view').dataset.org = info.organization.slug;
    byID('setup-password').focus();
  } catch (error) {
    clearHash();
    showSignIn();
    notify(error.message);
  }
}

byID('setup-view').addEventListener('submit', event => {
  event.preventDefault();
  const form = event.currentTarget;
  void run(async () => {
    const password = byID('setup-password').value;
    if (password.length < 10) throw new Error('密码至少需要 10 个字符。');
    if (password !== byID('setup-confirm').value) throw new Error('两次输入的密码不一致。');
    const result = await request('/v1/auth/setup', 'POST', { token: setupToken, password });
    setupToken = null;
    form.reset();
    clearHash();
    byID('login-org').value = result.organization ?? form.dataset.org ?? '';
    byID('login-email').value = result.email ?? '';
    if (byID('login-org').value) localStorage.setItem('desk.org', byID('login-org').value);
    showSignIn();
    notify('密码已设置，请登录。');
  }, event.submitter);
});

// ---- Two-factor ----

function totpEnrollment(onEnabled) {
  const box = node('div', undefined, 'totp');
  const start = node('button', '开始设置两步验证', 'primary');
  start.type = 'button';
  const setup = node('div', undefined, 'totp-setup');
  setup.hidden = true;
  const qr = node('div', undefined, 'qr');
  const image = node('img');
  image.alt = '两步验证二维码';
  image.width = 184;
  image.height = 184;
  qr.append(image);
  const secretLine = node('div', undefined, 'actions');
  const secret = node('code', '', 'secret');
  const copy = node('button', '复制密钥', 'secondary');
  copy.type = 'button';
  secretLine.append(node('span', '无法扫码时手动输入密钥：'), secret, copy);
  const form = node('form', undefined, 'create totp-form');
  const input = node('input');
  Object.assign(input, { inputMode: 'numeric', autocomplete: 'one-time-code', maxLength: 6, pattern: '[0-9]{6}', required: true,
    placeholder: '6 位验证码' });
  input.setAttribute('aria-label', '6 位验证码');
  const submit = node('button', '验证并启用', 'primary');
  form.append(input, submit);
  setup.append(qr, secretLine, form);
  box.append(start, setup);
  let raw = '';
  start.addEventListener('click', () => run(async () => {
    const result = await request('/v1/auth/totp/setup', 'POST');
    raw = result.secret;
    image.src = result.qr;
    secret.textContent = raw.match(/.{1,4}/g).join(' ');
    setup.hidden = false;
    start.hidden = true;
    input.focus();
  }, start));
  copy.addEventListener('click', () => run(async () => {
    if (!navigator.clipboard) throw new Error('请手动抄写密钥。');
    await navigator.clipboard.writeText(raw);
    notify('密钥已复制。');
  }, copy));
  form.addEventListener('submit', event => {
    event.preventDefault();
    void run(async () => {
      try {
        await request('/v1/auth/totp/enable', 'POST', { code: input.value.trim() });
      } catch (error) {
        input.select();
        throw error;
      }
      await onEnabled();
    }, event.submitter);
  });
  return box;
}

function renderAccountTotp() {
  const container = byID('account-totp');
  const { user, organization } = session;
  if (!user.totpEnabled) {
    container.replaceChildren(node('p', '还没有启用两步验证。启用后，使用密码登录时还需要输入验证器应用中的验证码。'),
      totpEnrollment(async () => {
        await loadSession();
        renderAccount();
        notify('两步验证已启用。');
      }));
    return;
  }
  const status = node('p');
  status.append(node('span', '已启用', 'status ready'));
  if (organization.requireTotp) {
    status.append(' 你的组织要求启用两步验证。');
    container.replaceChildren(status);
    return;
  }
  const form = node('form', undefined, 'create totp-form');
  const input = node('input');
  Object.assign(input, { inputMode: 'numeric', autocomplete: 'one-time-code', maxLength: 6, pattern: '[0-9]{6}', required: true,
    placeholder: '6 位验证码' });
  input.setAttribute('aria-label', '6 位验证码');
  form.append(input, node('button', '关闭两步验证', 'secondary'));
  form.addEventListener('submit', event => {
    event.preventDefault();
    void run(async () => {
      await request('/v1/auth/totp/disable', 'POST', { code: input.value.trim() });
      await loadSession();
      renderAccount();
      notify('两步验证已关闭。');
    }, event.submitter);
  });
  container.replaceChildren(status, form);
}

// ---- Shared helpers ----

const displayDate = timestamp => timestamp == null ? '—' : new Date(timestamp).toLocaleString('zh-CN', { hour12: false });

function option(value, text) {
  const element = node('option', text);
  element.value = value;
  return element;
}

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

function badge(text, style) {
  const cell = node('td');
  cell.append(node('span', text, `status ${style ?? ''}`.trim()));
  return cell;
}

function emptyRow(text, columns) {
  const row = node('tr');
  const cell = node('td', text, 'empty');
  cell.colSpan = columns;
  row.append(cell);
  return row;
}

function checklist(items, selected, emptyText, disabled) {
  if (!items.length) return node('span', emptyText, 'empty');
  const checks = node('div', undefined, 'assignments');
  const chosen = new Set(selected);
  for (const item of items) {
    const label = node('label');
    const checkbox = node('input');
    checkbox.type = 'checkbox';
    checkbox.value = item.id;
    checkbox.checked = chosen.has(item.id);
    checkbox.disabled = disabled;
    label.append(checkbox, item.name || item.email);
    checks.append(label);
  }
  return checks;
}
const checkedValues = container => [...container.querySelectorAll('input:checked')].map(check => check.value);

// ---- Devices ----

let displayedDevice = null;
const passwordDialog = byID('device-details');

function closePasswordView() {
  displayedDevice = null;
}
passwordDialog.querySelector('form').addEventListener('submit', closePasswordView);
passwordDialog.addEventListener('cancel', closePasswordView);
passwordDialog.addEventListener('close', () => {
  if (!passwordDialog.open) closePasswordView();
});

function details(device) {
  displayedDevice = device;
  byID('detail-title').textContent = device.name;
  const platformLabel = device.platform === 'macos' ? 'macOS' : device.platform === 'windows' ? 'Windows' : (device.platform ?? '');
  const versionText = [platformLabel, device.clientVersion].filter(Boolean).join(' ') || '—';
  const displayCount = Array.isArray(device.displays) && device.displays.length
    ? `${device.displays.length} 台（${device.displays.map(d => `${d.name || `#${d.index + 1}`} ${d.width}×${d.height}`).join('、')}）`
    : '默认主屏';
  const fields = [
    ['设备码', device.code ?? '—'], ['状态', deviceStatus(device)[0]], ['客户端版本', versionText],
    ['无人值守服务', device.unattended ? '已启用（支持锁屏与 UAC）' : '仅登录会话'],
    ['显示器', displayCount],
    ['注册时间', displayDate(device.registeredAt)], ['私网地址', device.address ?? '等待组网'], ['最近心跳', displayDate(device.lastSeen)],
  ];
  byID('detail-fields').replaceChildren(...fields.flatMap(([label, value]) => [node('dt', label), node('dd', value)]));
  byID('device-details').showModal();
}

function renderDevice(device) {
  const row = node('tr');
  const [status, style] = deviceStatus(device);
  const address = node('td');
  address.append(node('code', device.address ?? '—'));
  const controls = node('td');
  controls.append(action('查看', () => details(device)));
  if (can('manage')) {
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
    controls.append(' ', toggle, ' ', remove);
  }
  row.append(node('td', device.name), node('td', device.code ?? '—'), badge(status, style), address,
    node('td', displayDate(device.lastSeen)), controls);
  return row;
}

function showDevices({ devices, invitation, pendingDevices }) {
  registrations = devices;
  const active = devices.filter(device => !device.disabled);
  const ready = active.filter(device => device.status === 'ready').length;
  byID('fleet-total').textContent = devices.length;
  byID('fleet-ready').textContent = ready;
  byID('fleet-attention').textContent = active.length - ready;
  byID('counts').textContent = invitation
    ? `待审批 ${pendingDevices ?? 0} · 未使用配置 ${invitation.pending} · 已过期配置 ${invitation.expired}` : '';
  renderDeviceList();
}

function renderDeviceList() {
  const query = byID('device-search').value.trim().toLowerCase();
  const matches = registrations.filter(device => [device.name, device.code ?? '', device.id, device.address ?? '']
    .some(value => value.toLowerCase().includes(query)));
  byID('device-rows').replaceChildren(...(matches.length ? matches.map(renderDevice)
    : [emptyRow(query ? '没有匹配的设备。' : '还没有注册的设备。', 6)]));
}

let updatingDevices = false;
setInterval(async () => {
  const current = generation;
  const canRefresh = () => current === generation && can('read') && currentView() === 'devices' && !busy && !document.hidden &&
    !byID('console').hidden && !passwordDialog.open && !byID('enrollment-dialog').open &&
    !byID('device-rows').contains(document.activeElement);
  if (updatingDevices || !canRefresh()) return;
  updatingDevices = true;
  try {
    const snapshot = await request('/v1/admin/devices');
    if (canRefresh()) {
      data.devices = snapshot.devices;
      data.controllers = snapshot.controllers;
      showDevices(snapshot);
    }
  } catch {
    // Keep the last confirmed device list. Manual refresh can show the error.
  } finally {
    updatingDevices = false;
  }
}, 15_000);

// ---- Controllers ----

function renderController(controller) {
  const row = node('tr');
  const manage = can('manage');
  const assignments = node('td');
  const checks = checklist(data.devices, controller.deviceIDs ?? [], '暂无可分配设备', !manage);
  assignments.append(checks);
  const controls = node('td');
  if (manage) {
    const save = action('保存', async () => {
      await request(`/v1/admin/controllers/${controller.id}`, 'PATCH', { deviceIDs: checkedValues(checks) });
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
  } else {
    controls.append(node('span', '—', 'empty'));
  }
  const name = node('td', controller.disabled ? `${controller.name}（已暂停）` : controller.name);
  if (controller.userID) name.append(node('span', `（${controller.userName ?? '成员'} 的个人控制端）`, 'muted'));
  row.append(name, assignments, controls);
  return row;
}

function renderControllers() {
  byID('controller-rows').replaceChildren(...(data.controllers.length
    ? data.controllers.map(renderController)
    : [emptyRow('创建控制端后，可以在这里分配设备。', 3)]));
}

// ---- People ----

function loginMethod(user) {
  if (user.sso && user.hasPassword) return '密码 · SSO';
  if (user.sso) return 'SSO';
  return user.hasPassword ? '密码' : '待设置密码';
}

function showSetupLink(token, expires) {
  byID('setup-link-url').value = `${location.origin}/admin#setup=${token}`;
  byID('setup-link-expiry').textContent = expires ? `有效期至 ${displayDate(expires)}。请通过安全渠道发送给对方。` : '';
  byID('setup-link-box').hidden = false;
  byID('setup-link-url').select();
}

function closeSetupLink() {
  byID('setup-link-url').value = '';
  byID('setup-link-box').hidden = true;
}

function renderUser(user) {
  const row = node('tr');
  const self = mode === 'account' && session?.user?.id === user.id;
  const editable = can('users') && !self && (user.role !== 'owner' || role() === 'owner');
  const name = node('td', user.name || '—');
  if (self) name.append(node('span', '（你）', 'muted'));
  const controls = node('td');
  if (editable) {
    const wrap = node('div', undefined, 'row-actions');
    const select = node('select');
    select.setAttribute('aria-label', `${user.email} 的角色`);
    select.append(...assignableRoles.filter(item => item !== 'owner' || role() === 'owner').map(item => option(item, roleNames[item])));
    select.value = user.role;
    const save = action('保存角色', async () => {
      await request(`/v1/admin/users/${user.id}`, 'PATCH', { role: select.value });
      await refresh();
      notify(`已将「${user.name || user.email}」设为${roleNames[select.value]}。`);
    });
    const toggle = action(user.disabled ? '启用' : '暂停', async () => {
      if (!user.disabled && !confirm(`暂停「${user.name || user.email}」？其登录会话和个人控制端连接会立即结束。`)) return;
      await request(`/v1/admin/users/${user.id}`, 'PATCH', { disabled: !user.disabled });
      await refresh();
    });
    const reset = action('重置密码', async () => {
      if (!confirm(`为「${user.name || user.email}」生成新的设置密码链接？当前密码会立即失效。`)) return;
      const resetTotp = user.totpEnabled
        ? confirm('是否同时清除该成员的两步验证？\n确定：清除两步验证；取消：保留两步验证。') : false;
      const result = await request(`/v1/admin/users/${user.id}/reset`, 'POST', { resetTotp });
      await refresh();
      showSetupLink(result.setupToken, result.setupExpires);
    });
    const remove = action('删除', async () => {
      if (!confirm(`删除「${user.name || user.email}」？其个人控制端和授权会一并删除。`)) return;
      await request(`/v1/admin/users/${user.id}`, 'DELETE');
      await refresh();
      notify(`已删除「${user.name || user.email}」。`);
    });
    wrap.append(select, save, toggle, reset, remove);
    controls.append(wrap);
  } else {
    controls.append(node('span', '—', 'empty'));
  }
  row.append(name, node('td', user.email), node('td', roleNames[user.role] ?? user.role),
    user.disabled ? badge('已暂停', 'warning') : badge('正常', 'ready'),
    user.totpEnabled ? badge('已启用', 'ready') : badge('未启用'), node('td', loginMethod(user)),
    node('td', displayDate(user.lastLoginAt)), controls);
  return row;
}

function renderPeople() {
  byID('user-rows').replaceChildren(...(data.users.length ? data.users.map(renderUser) : [emptyRow('还没有成员。', 8)]));
}

byID('invite-user').addEventListener('submit', event => {
  event.preventDefault();
  const form = event.currentTarget;
  void run(async () => {
    const created = await request('/v1/admin/users', 'POST', {
      email: byID('invite-email').value.trim(), name: byID('invite-name').value.trim(), role: byID('invite-role').value,
    });
    form.reset();
    byID('invite-role').value = 'member';
    await refresh();
    showSetupLink(created.setupToken, created.setupExpires);
  }, event.submitter);
});
byID('copy-setup-link').addEventListener('click', () => void copyField(byID('setup-link-url'), '设置密码链接已复制。'));
byID('close-setup-link').addEventListener('click', closeSetupLink);

// ---- Groups and grants ----

const groupKinds = {
  device: { path: 'device-groups', field: 'deviceIDs', rows: 'device-group-rows', members: () => data.devices,
    groups: () => data.deviceGroups, empty: '暂无设备', none: '还没有设备分组。', label: '设备分组' },
  user: { path: 'user-groups', field: 'userIDs', rows: 'user-group-rows', members: () => data.users,
    groups: () => data.userGroups, empty: '暂无成员', none: '还没有用户组。', label: '用户组' },
};

function renderGroup(kind, group) {
  const config = groupKinds[kind];
  const manage = can('manage');
  const row = node('tr');
  const nameCell = node('td');
  const name = node('input');
  name.value = group.name;
  name.maxLength = 100;
  name.disabled = !manage;
  name.setAttribute('aria-label', `${config.label}名称`);
  nameCell.append(name);
  const members = node('td');
  const checks = checklist(config.members(), group[config.field] ?? [], config.empty, !manage);
  members.append(checks);
  const controls = node('td');
  if (manage) {
    const save = action('保存', async () => {
      await request(`/v1/admin/${config.path}/${group.id}`, 'PATCH', { name: name.value.trim(), [config.field]: checkedValues(checks) });
      await refresh();
      notify(`${config.label}「${name.value.trim()}」已保存。`);
    });
    const remove = action('删除', async () => {
      if (!confirm(`删除${config.label}「${group.name}」？相关授权会一并删除。`)) return;
      await request(`/v1/admin/${config.path}/${group.id}`, 'DELETE');
      await refresh();
      notify(`已删除${config.label}「${group.name}」。`);
    });
    controls.append(save, ' ', remove);
  } else {
    controls.append(node('span', '—', 'empty'));
  }
  row.append(nameCell, members, controls);
  return row;
}

const subjectLabels = { user: '用户', user_group: '用户组', controller: '控制端' };
const targetLabels = { device: '设备', device_group: '设备分组' };

function renderGrant(grant) {
  const row = node('tr');
  const subject = node('td');
  subject.append(node('span', subjectLabels[grant.subjectType] ?? grant.subjectType, 'status'), ' ', grant.subjectName ?? grant.subjectID);
  const target = node('td');
  target.append(node('span', targetLabels[grant.targetType] ?? grant.targetType, 'status'), ' ', grant.targetName ?? grant.targetID);
  const controls = node('td');
  if (can('manage')) {
    controls.append(action('删除', async () => {
      if (!confirm(`删除授权：${grant.subjectName ?? ''} → ${grant.targetName ?? ''}？`)) return;
      await request(`/v1/admin/grants/${grant.id}`, 'DELETE');
      await refresh();
      notify('授权已删除。');
    }));
  } else {
    controls.append(node('span', '—', 'empty'));
  }
  row.append(subject, target, node('td', displayDate(grant.createdAt)), controls);
  return row;
}

function fillSelect(select, items, emptyText) {
  const previous = select.value;
  select.replaceChildren(...(items.length ? items.map(item => option(item.id, item.name || item.email)) : [option('', emptyText)]));
  if (items.some(item => item.id === previous)) select.value = previous;
}

function updateGrantSubjects() {
  const type = byID('grant-subject-type').value;
  const items = type === 'user' ? data.users : type === 'user_group' ? data.userGroups : data.controllers;
  fillSelect(byID('grant-subject'), items, `暂无${subjectLabels[type]}`);
}

function updateGrantTargets() {
  const type = byID('grant-target-type').value;
  fillSelect(byID('grant-target'), type === 'device' ? data.devices : data.deviceGroups, `暂无${targetLabels[type]}`);
}

function renderAccess() {
  byID('grant-rows').replaceChildren(...(data.grants.length ? data.grants.map(renderGrant) : [emptyRow('还没有授权。', 4)]));
  for (const kind of Object.keys(groupKinds)) {
    const config = groupKinds[kind];
    const groups = config.groups();
    byID(config.rows).replaceChildren(...(groups.length ? groups.map(group => renderGroup(kind, group)) : [emptyRow(config.none, 3)]));
  }
  updateGrantSubjects();
  updateGrantTargets();
}

byID('grant-subject-type').addEventListener('change', updateGrantSubjects);
byID('grant-target-type').addEventListener('change', updateGrantTargets);
byID('create-grant').addEventListener('submit', event => {
  event.preventDefault();
  void run(async () => {
    const body = {
      subjectType: byID('grant-subject-type').value, subjectID: byID('grant-subject').value,
      targetType: byID('grant-target-type').value, targetID: byID('grant-target').value,
    };
    if (!body.subjectID || !body.targetID) throw new Error('请选择授权对象和可控制的设备。');
    await request('/v1/admin/grants', 'POST', body);
    await refresh();
    notify('授权已添加。');
  }, event.submitter);
});

for (const kind of Object.keys(groupKinds)) {
  const config = groupKinds[kind];
  byID(`create-${kind}-group`).addEventListener('submit', event => {
    event.preventDefault();
    const form = event.currentTarget;
    void run(async () => {
      const name = byID(`${kind}-group-name`).value.trim();
      await request(`/v1/admin/${config.path}`, 'POST', { name, [config.field]: [] });
      form.reset();
      await refresh();
      notify(`已创建${config.label}「${name}」。`);
    }, event.submitter);
  });
}

// ---- Activity ----

const sessionMethods = {
  assigned: '已分配', password: '连接密码', assistance: '临时协助', 'external-assistance': '跨组织协助',
};
const endReasons = {
  released: '主动结束', expired: '超时', 'access-revoked': '权限撤销', 'controller-disabled': '控制端暂停',
  'controller-deleted': '控制端删除', 'device-disabled': '设备暂停', 'device-deleted': '设备删除',
  'password-rotated': '密码更换', 'organization-disabled': '组织暂停', 'user-disabled': '用户暂停', 'user-deleted': '用户删除',
  'host-rejected': '被控端拒绝', 'host-disconnected': '被控端断开', 'consent-timeout': '确认超时',
  'subscription-expired': '订阅到期', 'network-shard-changed': '组网分片切换',
};
const actorTypes = {
  user: '用户', 'org-token': 'API 令牌', platform: '平台', controller: '控制端', device: '设备', 'billing-webhook': '计费系统',
};
const lifecycleLabels = {
  trialing: '试用中', active: '正常订阅', grace: '宽限期', past_due: '账单逾期', expired: '已到期', suspended: '已暂停',
};

byID('export-sessions-csv').addEventListener('click', event => run(async () => {
  await downloadEndpoint('/v1/admin/sessions/export?format=csv', 'desk-sessions.csv');
  notify('会话记录 CSV 已导出。');
}, event.currentTarget));

byID('export-audit-csv').addEventListener('click', event => run(async () => {
  await downloadEndpoint('/v1/admin/audit/export?format=csv', 'desk-audit.csv');
  notify('审计日志 CSV 已导出。');
}, event.currentTarget));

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
  const userNames = new Map(data.users.map(user => [user.id, user.name || user.email]));
  byID('audit-rows').replaceChildren(...(events.length ? events.map(item => {
    const row = node('tr');
    const target = item.targetType ? `${item.targetType} ${item.targetID ?? ''}`.trim() : '—';
    const actorType = actorTypes[item.actorType] ?? item.actorType;
    const actorName = item.actorName ?? (item.actorType === 'user' ? userNames.get(item.actorID) : null);
    row.append(node('td', displayDate(item.at)), node('td', actorName ? `${actorType} · ${actorName}` : actorType), node('td', item.action),
      node('td', target), node('td', item.sourceIP ?? '—'));
    return row;
  }) : [emptyRow('还没有审计记录。', 5)]));
}

function renderBillingBanner(billing) {
  const banner = byID('billing-banner');
  if (!billing) {
    banner.hidden = true;
    return;
  }
  if (billing.expired) {
    banner.textContent = `当前组织的${billing.plan.name}已到期，新设备登记与新远控会话已暂停，请联系平台续费升级。`;
    banner.className = 'billing-banner warning';
    banner.hidden = false;
  } else if (billing.inGracePeriod) {
    banner.textContent = `订阅已过到期日，当前处于宽限期（至 ${displayDate(billing.graceUntil)}）：现有远控不中断，但暂停登记新设备，请尽快续费。`;
    banner.className = 'billing-banner warning';
    banner.hidden = false;
  } else if (billing.lifecycleState === 'past_due') {
    banner.textContent = '当前账单逾期未结清，请及时处理以免影响服务。';
    banner.className = 'billing-banner warning';
    banner.hidden = false;
  } else if (billing.lifecycleState === 'trialing' && billing.expiresAt) {
    banner.textContent = `企业试用中（设备上限 ${billing.limits.deviceLimit ?? '不限'} 台），试用到期时间：${displayDate(billing.expiresAt)}。`;
    banner.className = 'billing-banner';
    banner.hidden = false;
  } else {
    banner.hidden = true;
  }
}

// ---- Settings ----

async function refreshSettings() {
  const [organization, billing, sso] = await Promise.all([
    request('/v1/admin/organization'), request('/v1/admin/billing'), request('/v1/admin/sso'),
  ]);
  isPlatformAdmin = Boolean(organization.isPlatformAdmin);
  renderBillingBanner(billing);
  byID('org-slug').textContent = organization.slug;
  const stateLabel = lifecycleLabels[billing.lifecycleState] ?? billing.lifecycleState;
  byID('org-plan').textContent = `${billing.plan?.name ?? organization.plan}（${stateLabel}）`;
  byID('org-usage').textContent = `${billing.usage.deviceCount} / ${billing.limits.deviceLimit ?? '不限'}`;
  byID('org-user-usage').textContent = `${billing.usage.userCount} / ${billing.limits.userLimit ?? '不限'}`;
  byID('org-session-usage').textContent = `${billing.usage.activeSessionCount} / ${billing.limits.concurrentSessionLimit ?? '不限'}`;
  byID('org-expires').textContent = billing.expiresAt ? displayDate(billing.expiresAt) : '长期有效';
  byID('org-name').value = organization.name;
  byID('org-external').checked = Boolean(organization.allowExternalAssistance);
  byID('org-require-consent').checked = Boolean(organization.requireHostConsent);
  byID('org-require-totp').checked = Boolean(organization.requireTotp);
  byID('org-allow-clipboard').checked = organization.allowClipboard !== false;
  byID('org-allow-file-transfer').checked = organization.allowFileTransfer !== false;
  byID('org-allow-privacy-screen').checked = organization.allowPrivacyScreen !== false;
  byID('org-allow-remote-lock').checked = organization.allowRemoteLock !== false;
  byID('org-max-file-mb').value = String(organization.maxFileTransferMb ?? 50);

  byID('billing-email').value = billing.organization.billingEmail ?? '';
  byID('billing-custom-domain').value = billing.organization.customDomain ?? '';
  byID('billing-custom-domain').disabled = !billing.features.customDomain || !can('sso');
  byID('billing-month-stats').textContent =
    `本月（${billing.usage.month}）累计会话 ${billing.usage.monthSessionCount} 次，累计远控时长 ${billing.usage.monthSessionMinutes} 分钟。`;

  byID('sso-redirect').value = sso.redirectUri ?? '';
  const config = sso.config;
  byID('sso-enabled').checked = Boolean(config?.enabled);
  byID('sso-issuer').value = config?.issuer ?? '';
  byID('sso-client-id').value = config?.clientId ?? '';
  byID('sso-client-secret').value = '';
  byID('sso-client-secret').placeholder = config ? '已保存，留空则不修改' : '';
  byID('sso-client-secret').required = !config;
  byID('sso-domains').value = (config?.allowedDomains ?? []).join(', ');
  byID('sso-auto-role').value = config?.autoCreateRole ?? '';
  byID('sso-updated').textContent = config ? `最近更新：${displayDate(config.updatedAt)}` : '';
  byID('sso-updated').hidden = !config;
  byID('sso-delete').disabled = !config;
}

byID('billing-form').addEventListener('submit', event => {
  event.preventDefault();
  void run(async () => {
    const emailRaw = byID('billing-email').value.trim();
    const domainRaw = byID('billing-custom-domain').value.trim().toLowerCase();
    await request('/v1/admin/billing', 'PATCH', {
      billingEmail: emailRaw || null,
      ...(byID('billing-custom-domain').disabled ? {} : { customDomain: domainRaw || null }),
    });
    await refreshSettings();
    notify('账单联系人与专属域名设置已保存。');
  }, event.submitter);
});

byID('organization-form').addEventListener('submit', event => {
  event.preventDefault();
  void run(async () => {
    const maxFileTransferMb = Number(byID('org-max-file-mb').value);
    if (!Number.isInteger(maxFileTransferMb) || maxFileTransferMb < 1 || maxFileTransferMb > 102_400) {
      throw new Error('单文件传输上限需为 1–102400 之间的整数（MB）。');
    }
    await request('/v1/admin/organization', 'PATCH', {
      name: byID('org-name').value.trim(), allowExternalAssistance: byID('org-external').checked,
      requireHostConsent: byID('org-require-consent').checked, requireTotp: byID('org-require-totp').checked,
      allowClipboard: byID('org-allow-clipboard').checked,
      allowFileTransfer: byID('org-allow-file-transfer').checked,
      allowPrivacyScreen: byID('org-allow-privacy-screen').checked,
      allowRemoteLock: byID('org-allow-remote-lock').checked,
      maxFileTransferMb,
    });
    await refreshSettings();
    if (mode === 'account') {
      await loadSession();
      showIdentity();
    }
    notify('组织设置已保存。');
  }, event.submitter);
});

byID('sso-form').addEventListener('submit', event => {
  event.preventDefault();
  void run(async () => {
    const body = {
      enabled: byID('sso-enabled').checked, issuer: byID('sso-issuer').value.trim(), clientId: byID('sso-client-id').value.trim(),
      allowedDomains: byID('sso-domains').value.split(/[,，\s]+/).map(item => item.trim().toLowerCase()).filter(Boolean),
      autoCreateRole: byID('sso-auto-role').value || null,
    };
    const secret = byID('sso-client-secret').value;
    if (secret) body.clientSecret = secret;
    await request('/v1/admin/sso', 'PUT', body);
    await refreshSettings();
    notify('单点登录配置已保存。');
  }, event.submitter);
});

byID('sso-delete').addEventListener('click', event => run(async () => {
  if (!confirm('删除单点登录配置？成员将无法再通过单点登录进入，已有账号保留。')) return;
  await request('/v1/admin/sso', 'DELETE');
  await refreshSettings();
  notify('单点登录配置已删除。');
}, event.currentTarget));
byID('copy-sso-redirect').addEventListener('click', () => void copyField(byID('sso-redirect'), '回调地址已复制。'));

// ---- Platform Operations (DESK_ADMIN_KEY) ----

const planOptions = [
  ['trial', '企业试用版'],
  ['starter', '基础版'],
  ['business', '商业版'],
  ['enterprise', '企业旗舰版'],
  ['standard', '标准版'],
];

async function refreshPlatform() {
  if (!isPlatformAdmin) return;
  const [orgs, shardData] = await Promise.all([
    request('/v1/platform/organizations'),
    request('/v1/platform/network-shards'),
  ]);
  const shardIds = (shardData.shards ?? []).map(s => s.id);
  const monthInput = byID('platform-billing-month');
  if (!monthInput.value) {
    const nowDate = new Date();
    monthInput.value = `${nowDate.getUTCFullYear()}-${String(nowDate.getUTCMonth() + 1).padStart(2, '0')}`;
  }

  byID('platform-org-rows').replaceChildren(...(orgs.length ? orgs.map(org => {
    const row = node('tr');
    const title = node('td');
    title.append(node('strong', org.name), node('span', ` (${org.slug})`, 'muted'));

    const planCell = node('td');
    const planSelect = node('select');
    planSelect.append(...planOptions.map(([val, label]) => option(val, label)));
    if (!planOptions.some(([val]) => val === org.plan)) planSelect.append(option(org.plan, org.plan));
    planSelect.value = org.plan;
    planCell.append(planSelect);

    const tone = org.disabled || org.lifecycleState === 'expired'
      ? 'warning'
      : (org.lifecycleState === 'grace' || org.lifecycleState === 'past_due' ? 'warning' : 'ready');
    const stateCell = badge(lifecycleLabels[org.lifecycleState] ?? org.lifecycleState, tone);

    const devCell = node('td');
    const devInput = node('input');
    devInput.type = 'number';
    devInput.min = '0';
    devInput.placeholder = '不限';
    devInput.value = org.deviceLimit ?? '';
    devCell.append(`${org.deviceCount} / `, devInput);

    const userCell = node('td');
    const userInput = node('input');
    userInput.type = 'number';
    userInput.min = '0';
    userInput.placeholder = '不限';
    userInput.value = org.userLimit ?? '';
    userCell.append(`${org.userCount} / `, userInput);

    const shardCell = node('td');
    const shardSelect = node('select');
    const allShards = shardIds.includes(org.networkShard) ? shardIds : [...shardIds, org.networkShard];
    shardSelect.append(...allShards.map(s => option(s, s)));
    shardSelect.value = org.networkShard;
    shardCell.append(shardSelect);

    const expCell = node('td');
    const expInput = node('input');
    expInput.type = 'date';
    expInput.value = org.expiresAt ? new Date(org.expiresAt).toISOString().slice(0, 10) : '';
    expCell.append(expInput);

    const opsCell = node('td');
    const wrap = node('div', undefined, 'row-actions');
    const initialExpiry = expInput.value;
    const saveBtn = action('保存', async () => {
      // Only send what the operator changed: the listed limits are the *effective* limits (plan defaults included),
      // re-sending them would pin plan defaults as per-organization overrides, and re-sending expiresAt would reset
      // a custom grace period and shift the expiry time to the end of the day.
      const body = {};
      if (planSelect.value !== org.plan) {
        body.plan = planSelect.value;
        if (planSelect.value === 'trial') body.billingStatus = 'trialing';
        else if (org.billingStatus === 'trialing') body.billingStatus = 'active';
      }
      const limit = (input, current, label) => {
        if (input.value === String(current ?? '')) return undefined;
        if (input.value === '') return null;
        const value = Number(input.value);
        if (!Number.isInteger(value) || value < 0) throw new Error(`${label}需为非负整数，留空表示不限。`);
        return value;
      };
      const deviceLimit = limit(devInput, org.deviceLimit, '设备上限');
      if (deviceLimit !== undefined) body.deviceLimit = deviceLimit;
      const userLimit = limit(userInput, org.userLimit, '成员上限');
      if (userLimit !== undefined) body.userLimit = userLimit;
      if (shardSelect.value !== org.networkShard) body.networkShard = shardSelect.value;
      if (expInput.value !== initialExpiry) body.expiresAt = expInput.value ? Date.parse(`${expInput.value}T23:59:59Z`) : null;
      if (!Object.keys(body).length) {
        notify('没有需要保存的修改。');
        return;
      }
      await request(`/v1/platform/organizations/${encodeURIComponent(org.id)}`, 'PATCH', body);
      await refreshPlatform();
      notify(`已更新组织「${org.name}」的套餐与配额。`);
    });
    wrap.append(saveBtn);
    if (org.id !== 'default') {
      const pauseBtn = action(org.disabled ? '恢复' : '暂停', async () => {
        if (!org.disabled && !confirm(`暂停组织「${org.name}」？其所有进行中远控会话将立即断开。`)) return;
        await request(`/v1/platform/organizations/${encodeURIComponent(org.id)}`, 'PATCH', { disabled: !org.disabled });
        await refreshPlatform();
        notify(`已${org.disabled ? '恢复' : '暂停'}组织「${org.name}」。`);
      });
      wrap.append(pauseBtn);
    }
    opsCell.append(wrap);

    row.append(title, planCell, stateCell, devCell, userCell, shardCell, expCell, opsCell);
    return row;
  }) : [emptyRow('暂无组织。', 8)]));
}

byID('platform-refresh').addEventListener('click', event => run(refreshPlatform, event.currentTarget));
byID('platform-export-billing').addEventListener('click', event => run(async () => {
  const month = byID('platform-billing-month').value;
  const query = month ? `?format=csv&month=${encodeURIComponent(month)}` : '?format=csv';
  await downloadEndpoint(`/v1/platform/billing/export${query}`, `desk-billing-${month || 'current'}.csv`);
  notify('月度账单 CSV 已导出。');
}, event.currentTarget));

byID('platform-create-org').addEventListener('submit', event => {
  event.preventDefault();
  const form = event.currentTarget;
  void run(async () => {
    const body = {
      name: byID('plat-org-name').value.trim(),
      slug: byID('plat-org-slug').value.trim().toLowerCase(),
      plan: byID('plat-org-plan').value,
    };
    const ownerEmail = byID('plat-owner-email').value.trim();
    const ownerName = byID('plat-owner-name').value.trim();
    if (ownerEmail || ownerName) {
      if (!ownerEmail || !ownerName) throw new Error('填写所有者时需同时提供邮箱与姓名。');
      body.owner = { email: ownerEmail, name: ownerName };
    }
    const created = await request('/v1/platform/organizations', 'POST', body);
    form.reset();
    byID('plat-org-plan').value = 'business';
    const setupPart = created.owner?.setupToken
      ? ` | 所有者设置密码链接：${location.origin}/admin#setup=${created.owner.setupToken}`
      : '';
    byID('platform-created-info').value = `组织 API 令牌：${created.token}${setupPart}`;
    byID('platform-created-box').hidden = false;
    await refreshPlatform();
    notify(`已开通组织「${created.name}」。`);
  }, event.submitter);
});
byID('copy-platform-created').addEventListener('click', () => void copyField(byID('platform-created-info'), '新组织开通凭据已复制。'));
byID('close-platform-created').addEventListener('click', () => {
  byID('platform-created-info').value = '';
  byID('platform-created-box').hidden = true;
});

// ---- My account ----

let myControllers = [];
let myDevices = [];

async function refreshAccount() {
  [myControllers, myDevices] = await Promise.all([request('/v1/me/controllers'), request('/v1/me/devices')]);
  renderAccount();
}

function renderAccount() {
  if (mode !== 'account' || !session) return;
  const { user, organization } = session;
  const fields = [['姓名', user.name || '—'], ['邮箱', user.email], ['角色', roleNames[user.role] ?? user.role],
    ['组织', `${organization.name}（${organization.slug}）`], ['登录方式', session.method === 'oidc' ? '单点登录' : '密码']];
  byID('profile-fields').replaceChildren(...fields.map(([label, value]) => {
    const item = node('div');
    item.append(node('dt', label), node('dd', value));
    return item;
  }));
  byID('my-controller-rows').replaceChildren(...(myControllers.length ? myControllers.map(controller => {
    const row = node('tr');
    const controls = node('td');
    controls.append(action('退出登录', async () => {
      if (!confirm(`让控制端「${controller.name}」退出登录？它需要重新申请才能使用。`)) return;
      await request(`/v1/me/controllers/${controller.id}`, 'DELETE');
      await refreshAccount();
      notify(`控制端「${controller.name}」已退出登录。`);
    }));
    row.append(node('td', controller.disabled ? `${controller.name}（已暂停）` : controller.name),
      node('td', displayDate(controller.createdAt)), controls);
    return row;
  }) : [emptyRow('还没有个人控制端。在控制端应用中申请后，打开审批链接即可添加。', 3)]));
  byID('my-device-rows').replaceChildren(...(myDevices.length ? myDevices.map(device => {
    const row = node('tr');
    row.append(node('td', device.name), node('td', device.code ?? '—'));
    return row;
  }) : [emptyRow('暂时没有授权给你的设备。', 2)]));
  byID('password-panel').hidden = !user.hasPassword;
  renderAccountTotp();
}

byID('password-form').addEventListener('submit', event => {
  event.preventDefault();
  const form = event.currentTarget;
  void run(async () => {
    const next = byID('new-password').value;
    if (next.length < 10) throw new Error('新密码至少需要 10 个字符。');
    if (next !== byID('confirm-password').value) throw new Error('两次输入的新密码不一致。');
    await request('/v1/auth/password', 'POST', { current: byID('current-password').value, next });
    form.reset();
    notify('密码已修改。');
  }, event.submitter);
});

// ---- Refresh and routing ----

async function refreshAdmin() {
  const [snapshot, users, groups, grants, orgInfo, billing] = await Promise.all([
    request('/v1/admin/devices'),
    request('/v1/admin/users'),
    request('/v1/admin/groups'),
    request('/v1/admin/grants'),
    request('/v1/admin/organization'),
    request('/v1/admin/billing'),
  ]);
  isPlatformAdmin = Boolean(orgInfo.isPlatformAdmin);
  renderBillingBanner(billing);
  Object.assign(data, {
    devices: snapshot.devices ?? [], controllers: snapshot.controllers ?? [], users: Array.isArray(users) ? users : users.users ?? [],
    deviceGroups: groups.deviceGroups ?? [], userGroups: groups.userGroups ?? [], grants: Array.isArray(grants) ? grants : grants.grants ?? [],
  });
  showDevices(snapshot);
  renderControllers();
  renderPeople();
  renderAccess();
  await refreshActivity();
}

async function refresh() {
  const tasks = [];
  if (can('read')) tasks.push(refreshAdmin());
  if (mode === 'account') tasks.push(refreshAccount());
  await Promise.all(tasks);
}

function viewAllowed(view) {
  if (['devices', 'controllers', 'people', 'access', 'activity'].includes(view)) return can('read');
  if (view === 'settings') return can('settings');
  if (view === 'platform') return mode === 'key' && isPlatformAdmin;
  if (view === 'account' || view === 'approve') return mode === 'account';
  return false;
}

function currentView() {
  const hash = location.hash.slice(1);
  if (/^approve=/.test(hash)) return mode === 'account' ? 'approve' : 'controllers';
  if (/^device-approve=/.test(hash) && can('read')) return 'devices';
  if (viewAllowed(hash)) return hash;
  return can('read') ? 'devices' : 'account';
}

async function route() {
  if (!mode || byID('console').hidden) return;
  const view = currentView();
  for (const section of byID('console').querySelectorAll('.view')) section.hidden = section.dataset.view !== view;
  for (const link of byID('navigation').querySelectorAll('a')) link.classList.toggle('active', link.dataset.view === view);
  const match = /^#(device-)?approve=([A-Fa-f0-9]{8})$/.exec(location.hash);
  if (match) {
    const code = match[2].toUpperCase();
    if (match[1]) {
      if (can('manage')) approvals.get('device').fill(code);
    } else if (mode === 'account') {
      fillPersonalApproval(code);
    } else {
      approvals.get('controller').fill(code);
    }
  }
  if (view === 'settings') {
    try {
      await refreshSettings();
    } catch (error) {
      notify(error.message);
    }
  } else if (view === 'platform') {
    try {
      await refreshPlatform();
    } catch (error) {
      notify(error.message);
    }
  }
}

window.addEventListener('hashchange', () => {
  const hash = location.hash;
  if (/^#sso-error=/.test(hash) || /^#setup=/.test(hash) || /^#verify-signup=/.test(hash)) {
    void handleSpecialHash();
    return;
  }
  void route();
});

byID('device-search').addEventListener('input', renderDeviceList);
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
    throw new Error('请从跨机可访问的 HTTPS 后台下载批量配置。当前本机地址无法跨机使用。');
  }
  const { invitation, expires, hostOnly } = await request('/v1/admin/deployments', 'POST', { limit: 20, hostOnly: true });
  downloadProfile('Desk Remote Deployment.json', { invitation, expires, deployment: true, hostOnly });
  notify('批量登记配置已下载，有效期 24 小时，最多登记 20 台设备（仅被控身份）。');
}, event.currentTarget));

byID('invite').addEventListener('click', event => run(async () => {
  const { invitation, expires } = await request('/v1/invitations', 'POST');
  downloadProfile('Desk Enrollment.json', { invitation, expires });
  await refresh();
  notify('单机登记配置已下载，有效期 1 小时。');
}, event.currentTarget));

const enrollmentDialog = byID('enrollment-dialog');
let latestEnrollment = null;

function enrollmentMessage(text) {
  byID('enrollment-message').textContent = text ?? '';
  byID('enrollment-message').hidden = !text;
}

function resetEnrollmentDialog() {
  latestEnrollment = null;
  byID('enrollment-result').hidden = true;
  byID('enrollment-link').value = '';
  byID('enrollment-msi-command').value = '';
  byID('enrollment-qr').removeAttribute('src');
  enrollmentMessage('');
}

byID('enroll-mode').addEventListener('change', () => {
  byID('enroll-limit-row').hidden = byID('enroll-mode').value !== 'deploy';
  resetEnrollmentDialog();
});
enrollmentDialog.addEventListener('close', resetEnrollmentDialog);
byID('open-enrollment').addEventListener('click', () => {
  resetEnrollmentDialog();
  byID('enroll-limit-row').hidden = byID('enroll-mode').value !== 'deploy';
  enrollmentDialog.showModal();
});

byID('generate-enrollment').addEventListener('click', async event => {
  const button = event.currentTarget;
  button.disabled = true;
  enrollmentMessage('');
  try {
    const deployMode = byID('enroll-mode').value === 'deploy';
    const limit = Number(byID('enroll-limit').value || 20);
    const result = deployMode
      ? await request('/v1/admin/deployments', 'POST', { limit, hostOnly: true })
      : await request('/v1/invitations', 'POST');
    latestEnrollment = { ...result, deployMode, limit };
    byID('enrollment-link').value = result.link;
    byID('enrollment-qr').src = result.qr;
    const modeFlag = deployMode ? ' MODE="deploy"' : ' MODE="invite"';
    byID('enrollment-msi-command').value = `msiexec /i DeskRemote.msi SERVER="${location.origin}" TICKET="${result.invitation}"${modeFlag} /qn`;
    byID('enrollment-expiry').textContent = deployMode
      ? `有效期至 ${displayDate(result.expires)}，最多登记 ${limit} 台设备（仅授予被控身份）。`
      : `有效期至 ${displayDate(result.expires)}，仅限 1 台设备使用。`;
    byID('enrollment-result').hidden = false;
    if (!deployMode) await refresh();
  } catch (error) {
    enrollmentMessage(error.message);
  } finally {
    button.disabled = false;
  }
});

byID('copy-enrollment-link').addEventListener('click', async () => {
  const field = byID('enrollment-link');
  field.select();
  try {
    await navigator.clipboard.writeText(field.value);
    enrollmentMessage('已复制一键登记链接。');
  } catch {
    enrollmentMessage('请按 ⌘C 或 Ctrl+C 复制。');
  }
});

byID('copy-enrollment-msi').addEventListener('click', async () => {
  const field = byID('enrollment-msi-command');
  field.select();
  try {
    await navigator.clipboard.writeText(field.value);
    enrollmentMessage('已复制 Windows MSI 部署命令。');
  } catch {
    enrollmentMessage('请按 ⌘C 或 Ctrl+C 复制。');
  }
});

byID('download-enrollment-file').addEventListener('click', () => {
  if (!latestEnrollment) return;
  const { invitation, expires, deployMode, hostOnly } = latestEnrollment;
  downloadProfile(
    deployMode ? 'Desk Remote Deployment.json' : 'Desk Enrollment.json',
    deployMode ? { invitation, expires, deployment: true, hostOnly } : { invitation, expires },
  );
});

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

// Account-mode controller approval: personal (any member) or shared (manage permission).
let personalCode = null;
const approveInput = byID('approve-code');
function fillPersonalApproval(code) {
  personalCode = null;
  byID('approve-details').hidden = true;
  approveInput.value = code;
  approveInput.focus();
}
approveInput.addEventListener('input', () => {
  personalCode = null;
  byID('approve-details').hidden = true;
});
byID('approve-form').addEventListener('submit', event => {
  event.preventDefault();
  void run(async () => {
    const code = approveInput.value.trim().toUpperCase();
    personalCode = null;
    byID('approve-details').hidden = true;
    const result = await request('/v1/me/controller-requests/inspect', 'POST', { code });
    if (approveInput.value.trim().toUpperCase() !== code) return;
    if (result.approved) {
      notify('该控制端申请已批准。');
      return;
    }
    personalCode = code;
    byID('approve-name').textContent = `控制端：${result.name}`;
    byID('approve-details').hidden = false;
  }, event.submitter);
});

async function finishApproval(path, destination, message) {
  if (!personalCode) return;
  const result = await request(path, 'POST', { code: personalCode });
  personalCode = null;
  byID('approve-form').reset();
  byID('approve-details').hidden = true;
  history.replaceState(null, '', `${location.pathname}${location.search}#${destination}`);
  await refresh();
  await route();
  notify(message(result.name));
}
byID('approve-personal').addEventListener('click', event => run(() => finishApproval('/v1/me/controller-requests/approve', 'account',
  name => `已将「${name}」添加为你的控制端。`), event.currentTarget));
byID('approve-shared').addEventListener('click', event => run(() => finishApproval('/v1/admin/controller-requests/approve',
  'controllers', name => `已创建共享控制端「${name}」。可以为它分配设备。`), event.currentTarget));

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

// ---- Start-up ----

async function handleSpecialHash() {
  const error = /^#sso-error=([A-Za-z0-9_-]{1,64})$/.exec(location.hash);
  if (error) {
    clearHash();
    if (!mode) showSignIn();
    notify(ssoErrors[error[1]] ?? `单点登录失败（${error[1]}）`);
    return true;
  }
  const verify = /^#verify-signup=([A-Za-z0-9_-]{32,128})$/.exec(location.hash);
  if (verify) {
    clearHash();
    if (mode) resetConsole();
    try {
      const created = await request('/v1/public/signup/verify', 'POST', { token: verify[1] });
      csrf = created.csrf;
      localStorage.setItem('desk.org', created.organization.slug);
      await loadSession();
      await enterConsole();
      notify(`欢迎使用！组织「${created.organization.name}」的 14 天企业试用已自动开通，现在可以点击右上角「生成登记链接」部署第一台设备。`);
    } catch (err) {
      showSignIn();
      notify(err.message);
    }
    return true;
  }
  const setup = /^#setup=([A-Za-z0-9_-]{32,128})$/.exec(location.hash);
  if (setup) {
    if (mode) {
      resetConsole();
    }
    await startSetup(setup[1]);
    return true;
  }
  return false;
}

async function start() {
  await loadPublicContext();
  if ((/^#setup=/.test(location.hash) || /^#verify-signup=/.test(location.hash)) && await handleSpecialHash()) return;
  const ssoError = /^#sso-error=/.test(location.hash);
  if (ssoError) {
    await handleSpecialHash();
    return;
  }
  try {
    await loadSession();
  } catch (error) {
    mode = null;
    session = null;
    csrf = '';
    showSignIn();
    if (error.status !== 401) notify(error.message);
    return;
  }
  try {
    await enterConsole();
  } catch (error) {
    notify(error.message);
  }
}

void start();
