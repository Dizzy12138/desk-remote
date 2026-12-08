const byID = id => document.getElementById(id);

const regionLabels = {
  cn: '中国大陆区（cn · 数据境内驻留）',
  global: '海外国际区（global）',
};

const compLabels = {
  operational: ['运行正常', 'ready'],
  degraded: ['服务降级', 'warning'],
  disabled: ['未启用', ''],
};

function renderComponent(id, state) {
  const el = byID(id);
  const [label, tone] = compLabels[state] ?? [state ?? '未知', 'warning'];
  el.textContent = '';
  const pill = document.createElement('span');
  pill.className = tone ? `status ${tone}` : 'status';
  pill.textContent = label;
  el.append(pill);
}

function renderCompliance(compliance) {
  const footer = byID('compliance-footer');
  const items = [compliance?.icpNumber, compliance?.psbNumber].filter(Boolean);
  if (!items.length) {
    footer.hidden = true;
    return;
  }
  footer.textContent = items.join(' · ');
  footer.hidden = false;
}

async function loadStatus() {
  const button = byID('refresh-status');
  button.disabled = true;
  try {
    const res = await fetch('/v1/public/status', { cache: 'no-store' });
    const data = await res.json();
    byID('status-product').textContent = data.productName || 'Desk Remote';
    byID('status-region').textContent = `区域：${data.region || 'default'}`;

    const banner = byID('overall-banner');
    if (data.ok) {
      banner.textContent = '所有核心服务当前运行正常。';
      banner.className = 'credential status-banner ready';
    } else {
      banner.textContent = '部分组件处于降级或维护状态，请查看下方详情。';
      banner.className = 'credential status-banner warning';
    }

    renderComponent('comp-api', data.components?.api);
    renderComponent('comp-db', data.components?.database);
    renderComponent('comp-bus', data.components?.clusterBus);
    renderComponent('comp-mesh', data.components?.managedNetwork);

    byID('meta-version').textContent = data.version ?? '—';
    byID('meta-region').textContent = regionLabels[data.region] ?? data.region ?? '—';
    byID('meta-signup').textContent = data.allowSelfSignup ? '已开放 14 天免费试用' : '仅管理员邀请开通';
    byID('meta-checked').textContent = data.checkedAt ? new Date(data.checkedAt).toLocaleString() : '—';
    renderCompliance(data.compliance);
  } catch {
    const banner = byID('overall-banner');
    banner.textContent = '无法连接状态检查接口，请稍后重试。';
    banner.className = 'credential status-banner warning';
  } finally {
    button.disabled = false;
  }
}

byID('refresh-status').addEventListener('click', () => void loadStatus());
void loadStatus();
setInterval(() => void loadStatus(), 30_000);
