// Manual integration fixture. Use a local disposable database, macOS GUI and a built DeskRTC.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { admin, startServer } from './helpers.mjs';
import { token } from '../src/util.mjs';

test('Mac approved video, disconnect and immediate reconnect', async t => {
  const { app, base, request } = await startServer(t);
  const host = token();
  const invitation = (await request('POST', '/v1/invitations', admin)).data.invitation;
  assert.equal((await request('POST', '/v1/enroll', null, { invitation, credential: host, name: 'Mac' })).status, 200);
  const ctrl = (await request('POST', '/v1/admin/controllers', admin, { name: 'Viewer' })).data;
  await app.desk.db.query('UPDATE organizations SET require_host_consent=true, allow_file_transfer=true, max_file_transfer_mb=10');
  const child = spawn('swift', ['test', '-Xswiftc', '-DDESK_RTC2', '--filter', 'rtcApprovedVideoAndReconnect'], {
    cwd: '..', stdio: 'inherit', env: { ...process.env, DESK_RTC_FIXTURE: base,
      DESK_RTC_HOST: host, DESK_RTC_VIEW: ctrl.key },
  });
  const [code] = await once(child, 'exit');
  assert.equal(code, 0);
});
