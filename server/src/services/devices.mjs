import { all, isUniqueViolation, one } from '../db.mjs';
import { issue } from '../errors.mjs';
import { nodeTag } from '../providers/headscale.mjs';
import { accessCode, durations } from '../util.mjs';

export const hostHealthReasons = new Map([
  ['network', '等待组网'],
  ['capture-permission', '被控端缺少录屏权限'],
  ['capture', '被控设备无法采集画面或初始化编码器'],
  ['starting', '正在启动串流服务'],
  ['stream', '被控端串流服务未就绪'],
  ['receive-disabled', '被控端已关闭接收连接'],
]);

export function deviceStatus({ lastSeen, ready, address }, timestamp) {
  if (lastSeen === null || lastSeen === undefined || timestamp - lastSeen >= durations.heartbeatTimeout) return 'offline';
  return address && ready ? 'ready' : 'unavailable';
}

/** Machine-readable reason for a device that is not ready, matching DeskHostIssue on the clients where possible. */
export function deviceStatusReason({ lastSeen, address, healthReason }, status) {
  if (status === 'ready') return null;
  if (lastSeen === null || lastSeen === undefined) return 'never-seen';
  if (status === 'offline') return 'offline';
  if (healthReason && hostHealthReasons.has(healthReason)) return healthReason;
  return address ? 'stream' : 'network';
}

export function deviceStatusDetail(device, status) {
  const reason = deviceStatusReason(device, status);
  if (reason === null) return '可接收连接';
  if (reason === 'never-seen') return '已登记，等待首次状态上报';
  if (reason === 'offline') return '设备离线';
  return hostHealthReasons.get(reason);
}

export function unavailable(device, status) {
  return issue(409, 'DEVICE_UNAVAILABLE', deviceStatusDetail(device, status), { reason: deviceStatusReason(device, status) });
}

/** Inserts a device with a globally unique 9-digit access code, enforcing the organization's device limit. */
export async function insertDevice(client, { id, orgId, name, address, credential }, timestamp) {
  const org = await one(client, 'SELECT device_limit FROM organizations WHERE id = $1 FOR UPDATE', [orgId]);
  if (org?.device_limit != null) {
    const { count } = await one(client, 'SELECT COUNT(*)::int AS count FROM devices WHERE org_id = $1', [orgId]);
    if (count >= org.device_limit) throw issue(403, 'DEVICE_LIMIT_REACHED', '组织设备数量已达到套餐上限');
  }
  for (let attempt = 0; ; attempt++) {
    await client.query('SAVEPOINT insert_device');
    try {
      await client.query(`
        INSERT INTO devices (id, org_id, name, address, credential, registered_at, access_code)
        VALUES ($1, $2, $3, $4, $5, $6, $7)
      `, [id, orgId, name.trim(), address ?? '', credential, timestamp, accessCode()]);
      await client.query('RELEASE SAVEPOINT insert_device');
      return;
    } catch (error) {
      await client.query('ROLLBACK TO SAVEPOINT insert_device');
      if (!isUniqueViolation(error)) throw error;
      if (error.constraint === 'devices_access_code_key' && attempt < 5) continue;
      if (error.constraint === 'devices_pkey') throw issue(409, 'DEVICE_ID_CONFLICT', '设备 ID 已被使用');
      if (error.constraint === 'devices_credential_key') throw issue(409, 'CREDENTIAL_CONFLICT', '该设备密钥已注册');
      throw error;
    }
  }
}

/** Network tag for a role. A deployed machine uses one node for both its host and controller identities. */
export async function networkTag(db, role, id) {
  if (role === 'controller' && await one(db, 'SELECT 1 FROM deployment_devices WHERE device_id = $1', [id])) {
    return nodeTag('host', id);
  }
  return nodeTag(role, id);
}

export async function deploymentDeviceIDs(db) {
  return new Set((await all(db, 'SELECT device_id FROM deployment_devices')).map(row => row.device_id));
}
