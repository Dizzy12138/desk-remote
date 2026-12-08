import { createHash, randomBytes, randomInt } from 'node:crypto';

export const token = () => randomBytes(32).toString('base64url');
export const hash = value => createHash('sha256').update(value).digest('hex');
export const tokenPattern = /^[A-Za-z0-9_-]{32,128}$/;
export const deviceIDPattern = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;
export const uuidPattern = '^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$';
export const approvalCodePattern = /^[A-F0-9]{8}$/;

export const durations = Object.freeze({
  heartbeatTimeout: 90_000,
  lease: 45_000,
  approval: 10 * 60_000,
  assistance: 10 * 60_000,
  invitation: 60 * 60_000,
  deployment: 24 * 60 * 60_000,
  admission: 280_000,
  attemptWindow: 60_000,
  sessionIdle: 30 * 60_000,
  sessionAbsolute: 12 * 60 * 60_000,
  userSetup: 72 * 60 * 60_000,
  oidcState: 10 * 60_000,
  loginLock: 15 * 60_000,
});

export function validToken(value) {
  return typeof value === 'string' && tokenPattern.test(value);
}

export function validName(name) {
  return typeof name === 'string' && Boolean(name.trim()) && name.length <= 100;
}

export function privateIPv4(value) {
  if (typeof value !== 'string' || !/^(0|[1-9]\d{0,2})(\.(0|[1-9]\d{0,2})){3}$/.test(value)) return false;
  const octets = value.split('.').map(Number);
  if (octets.some(number => number > 255)) return false;
  const [a, b] = octets;
  return a === 10 || (a === 100 && b >= 64 && b <= 127) ||
    (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
}

export const approvalCode = () => randomBytes(4).toString('hex').toUpperCase();
export const accessCode = () => String(randomInt(100_000_000, 1_000_000_000));
export const pairingPin = () => String(randomInt(0, 10_000)).padStart(4, '0');
export const generatedPassword = () => randomBytes(9).toString('base64url');
