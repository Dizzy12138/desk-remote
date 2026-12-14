// Check a pair of macOS coordinator logs without retaining addresses or keys.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const directions = new Set(['win-to-mac', 'mac-to-win']);
let perBatch;
for (const path of process.argv.slice(2)) {
  const log = readFileSync(path, 'utf8');
  const mode = log.match(/^Desk policy published for two disposable hosts\. (win-to-mac|mac-to-win)$/m)?.[1];
  assert.ok(directions.delete(mode), 'Missing or duplicate test direction');
  for (const event of [
    'Single-use Windows join granted.',
    'Both tag-to-IP mappings verified by Desk.',
    'Windows acknowledged final result',
    'Child exited mac-probe 0',
    'Temporary coordinator stopped and disposable state removed.',
  ]) assert.ok(log.includes(event), 'Missing coordinator event ' + event);
  assert.doesNotMatch(log, /^FAIL /m);
  assert.equal(log.match(/^Direct path verified, private endpoint=true,/gm)?.length, 2);
  const results = log.split('\n').filter(line => line.startsWith('{"Side":')).map(line => JSON.parse(line));
  assert.equal(results.length, 2);
  const mac = results.find(r => r.Side === 'desk-mac');
  const win = results.find(r => r.Side === 'desk-win');
  for (const [rx, tx] of [[mac, win], [win, mac]]) {
    assert.equal(rx.Direct, true);
    assert.equal(rx.BytesEachWay, 8 * 1024 * 1024);
    assert.match(rx.ReceivedSHA256, /^[a-f0-9]{64}$/);
    assert.equal(rx.ReceivedSHA256, tx.SentSHA256);
    assert.ok(rx.ReceiveMbps > 0);
  }
  const controller = mode === 'win-to-mac' ? win : mac;
  assert.ok(controller.UDPReplies > 0 && controller.UDPReplies <= 20);
  const batch = controller.PacketsPerBatch ?? 15;
  assert.ok([15, 87].includes(batch));
  perBatch ??= batch;
  assert.equal(batch, perBatch, 'Both runs must have the same rate');
  const sent = batch * 600;
  assert.ok(controller.SamplePackets > 0 && controller.SamplePackets <= sent);
  assert.ok(controller.CompleteBatches >= 0 && controller.CompleteBatches * batch <= controller.SamplePackets);
  console.log(JSON.stringify({
    mode, macReceiveMbps: mac.ReceiveMbps, winReceiveMbps: win.ReceiveMbps,
    echoReplies: controller.UDPReplies, roundTripMs: controller.UDPMeanMS,
    sampleReceived: controller.SamplePackets, sampleMissing: sent - controller.SamplePackets,
    targetMbps: 60 * batch * 1200 * 8 / 1e6, sampleSpanMs: controller.SampleSpanMS,
    batchGapP95Ms: controller.BatchGapP95MS, batchGapMaxMs: controller.BatchGapMaxMS,
    completeBatches: controller.CompleteBatches, bothHashesMatched: true,
  }));
}
assert.equal(directions.size, 0, 'Pass one coordinator log for each direction');
