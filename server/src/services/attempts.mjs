import { one } from '../db.mjs';
import { issue } from '../errors.mjs';

const approvalWindowMs = 15 * 60 * 1000;
const approvalMaxFailures = 10;

/**
 * Runs `work` (an approval-code lookup) under a per-actor failure budget. Approval codes are short enough to be
 * typed by hand, so every miss (`REQUEST_NOT_FOUND`) is counted and an actor that misses too often is locked out.
 * Keys should cover everything one attacker controls, e.g. `org:<id>` and `ip:<address>`.
 */
export async function withApprovalBudget(db, keys, timestamp, work) {
  for (const key of keys) {
    const row = await one(db, 'SELECT failures, window_ends FROM approval_attempts WHERE actor = $1', [key]);
    if (row && Number(row.window_ends) > timestamp && row.failures >= approvalMaxFailures) {
      throw issue(429, 'TOO_MANY_ATTEMPTS', '审批码错误次数过多，请 15 分钟后再试');
    }
  }
  try {
    return await work();
  } catch (error) {
    if (error?.code === 'REQUEST_NOT_FOUND') {
      for (const key of keys) {
        await db.query(`
          INSERT INTO approval_attempts (actor, failures, window_ends) VALUES ($1, 1, $2)
          ON CONFLICT (actor) DO UPDATE SET
            failures = CASE WHEN approval_attempts.window_ends <= $3 THEN 1 ELSE approval_attempts.failures + 1 END,
            window_ends = CASE WHEN approval_attempts.window_ends <= $3 THEN $2 ELSE approval_attempts.window_ends END
        `, [key, timestamp + approvalWindowMs, timestamp]);
      }
    }
    throw error;
  }
}
