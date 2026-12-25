import assert from 'node:assert/strict';
import test from 'node:test';
import { admin, startServer } from './helpers.mjs';
import { token } from '../src/util.mjs';

test('RTC needs an approved lease and keeps signaling isolated without mesh or TURN', async t => {
  const { request, app } = await startServer(t);
  assert.equal((await request('GET', '/v1/public/status')).data.capabilities.rtc,true);
  const host = token();
  const invite = await request('POST', '/v1/invitations', admin);
  const { data: { id } } = await request('POST', '/v1/enroll', null, {
    invitation: invite.data.invitation, credential: host, name: 'Air',
  });
  const make = async name => (await request('POST', '/v1/admin/controllers', admin, { name })).data;
  const ctrl = await make('Pro');
  const stranger = await make('Other');
  await request('PATCH', '/v1/admin/controllers/' + ctrl.id, admin, { deviceIDs: [id] });
  assert.equal((await request('POST','/v1/heartbeat',host,{ready:true,rtc:true,address:null})).status,200);
  const db = app.desk.db;
  await db.query('UPDATE organizations SET allow_file_transfer=false, require_host_consent=true');
  const path = '/v1/devices/' + id + '/session';
  assert.equal((await request('POST',path,ctrl.key,{})).status,409);
  const created = await request('POST',path,ctrl.key,{}, {'x-desk-transport':'rtc2'});
  assert.equal(created.data.state,'pending',JSON.stringify(created));
  const { lease } = created.data;
  const signal = (role, key, messages=[], offset=0, after=0) =>
    request('POST','/v1/' + role + '/sessions/' + lease + '/rtc', key, { messages, offset, after });
  assert.equal((await signal('host',host)).status,403);
  assert.equal((await request('POST','/v1/host/sessions/' + lease + '/decision',host,{approve:true})).status,200);
  const status = await request('GET','/v1/sessions/'+lease,ctrl.key);
  assert.equal(status.data.rtc,true);
  assert.equal(status.data.capabilities.fileTransfer,false);
  assert.equal((await request('GET','/v1/local-device',host)).data.activeSession.rtc,true);
  assert.equal(status.data.rtcFileMB,0);
  assert.equal((await request('GET','/v1/local-device',host)).data.activeSession.rtcFileMB,0);
  await db.query('UPDATE organizations SET allow_file_transfer=true, max_file_transfer_mb=25');
  assert.equal((await request('GET','/v1/local-device',host)).data.activeSession.rtcFileMB,25);
  assert.equal((await request('GET','/v1/sessions/'+lease,ctrl.key)).data.rtcFileMB,25);
  const offer = {kind:'offer',value:'v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 99\r\na=fingerprint:sha-256 AB:CD\r\n'};
  const ice = {kind:'ice',value:'candidate:1 1 udp 5 192.0.2.1 4567 typ host'};
  assert.equal((await signal('host',host,[offer,ice])).data.sent,2);
  assert.equal((await signal('host',host,[offer,ice])).data.sent,2);
  assert.equal((await signal('controller',stranger.key)).status,403);
  assert.equal((await signal('controller',ctrl.key,[offer])).status,400);
  assert.equal((await signal('controller',ctrl.key,[{kind:'ice',value:ice.value.replace('host','relay')}])).status,400);
  assert.deepEqual((await signal('controller',ctrl.key)).data.messages,[offer,ice]);
  assert.deepEqual((await signal('controller',ctrl.key,[],0,2)).data.messages,[]);
  const answer = {...offer,kind:'answer'};
  assert.equal((await signal('controller',ctrl.key,[answer])).data.sent,1);
  assert.deepEqual((await signal('host',host,[],2)).data.messages,[answer]);
  await request('DELETE','/v1/sessions/'+lease,ctrl.key);
  assert.equal((await signal('host',host)).status,403);
  await db.query('UPDATE organizations SET require_host_consent=false');
  const next = await request('POST',path,ctrl.key,{}, {'x-desk-transport':'rtc2'});
  assert.equal(next.data.state,'active');
  assert.equal(next.data.rtc,true);
  assert.notEqual(next.data.lease,lease);
  const endpoint = '/v1/controller/sessions/' + next.data.lease + '/rtc';
  const poll = {offset:0,after:0,messages:[]};
  assert.deepEqual((await request('POST',endpoint,ctrl.key,poll)).data.messages,[]);
  await db.query('UPDATE leases SET expires=0 WHERE id=$1',[next.data.lease]);
  assert.equal((await request('POST',endpoint,ctrl.key,poll)).status,403);
  assert.equal((await signal('host',host)).status,403);
});

test('isolated RTC coordinator only accepts native endpoints and always asks the host', async t => {
  const { request } = await startServer(t, { rtcLab:true, publicUrl:'https://rtc-test.example.org' });
  const { capabilities } = (await request('GET','/v1/public/status')).data;
  assert.equal(capabilities.rtcLab,true);
  assert.equal(capabilities.relayAllowed,false);
  assert.equal((await request('GET','/v1/network')).data.managed,false);
  const host = token();
  const { invitation } = (await request('POST','/v1/invitations',admin)).data;
  const { id } = (await request('POST','/v1/enroll',null,{invitation,credential:host,name:'Lab'})).data;
  const ctrl = (await request('POST','/v1/admin/controllers',admin,{name:'Lab viewer'})).data;
  await request('PATCH','/v1/admin/controllers/'+ctrl.id,admin,{deviceIDs:[id]});
  for (const body of [{ready:true,address:'100.64.0.2'}, {ready:true,rtc:true,address:'100.64.0.2'}]) {
    assert.equal((await request('POST','/v1/heartbeat',host,body)).status,409);
  }
  assert.equal((await request('POST','/v1/heartbeat',host,{ready:true,rtc:true,address:null})).status,200);
  const path = '/v1/devices/'+id+'/session';
  assert.equal((await request('POST',path,ctrl.key,{})).status,409);
  assert.equal((await request('POST',path,ctrl.key,{}, {'x-desk-transport':'rtc2'})).data.state,'pending');
});
