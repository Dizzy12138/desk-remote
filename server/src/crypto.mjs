import { createCipheriv, createDecipheriv, createHmac, hkdfSync, randomBytes, scrypt, timingSafeEqual } from 'node:crypto';
import { promisify } from 'node:util';

const scryptAsync = promisify(scrypt);

// ---------------------------------------------------------------------------------------------------------------
// Passwords: scrypt (memory-hard, built into Node; no native dependency so on-prem builds stay simple).
// Stored as scrypt$N$r$p$salt$hash so parameters can be raised later without breaking existing hashes.
// ---------------------------------------------------------------------------------------------------------------
const scryptParameters = { N: 32_768, r: 8, p: 1 };

export async function hashPassword(password) {
  const salt = randomBytes(16);
  const { N, r, p } = scryptParameters;
  const derived = await scryptAsync(password.normalize('NFKC'), salt, 32, { N, r, p, maxmem: 128 * N * r * 2 });
  return ['scrypt', N, r, p, salt.toString('base64url'), derived.toString('base64url')].join('$');
}

export async function verifyPassword(password, stored) {
  const [scheme, N, r, p, salt, expected] = stored?.split('$') ?? [];
  if (scheme !== 'scrypt') return false;
  const key = Buffer.from(expected, 'base64url');
  const derived = await scryptAsync(password.normalize('NFKC'), Buffer.from(salt, 'base64url'), key.length,
    { N: Number(N), r: Number(r), p: Number(p), maxmem: 128 * Number(N) * Number(r) * 2 });
  return timingSafeEqual(derived, key);
}

/** A hash to verify against when the account does not exist, so response time does not reveal it. */
export const dummyPasswordHash = await hashPassword(randomBytes(16).toString('hex'));

export function passwordProblem(password) {
  if (typeof password !== 'string' || password.length < 10) return '密码至少 10 个字符';
  if (password.length > 200) return '密码过长';
  if (new Set(password).size < 5) return '密码过于简单';
  return null;
}

// ---------------------------------------------------------------------------------------------------------------
// TOTP (RFC 6238, SHA-1, 6 digits, 30-second steps) — compatible with common authenticator apps.
// ---------------------------------------------------------------------------------------------------------------
const base32Alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

export function base32Encode(buffer) {
  let bits = 0;
  let value = 0;
  let output = '';
  for (const byte of buffer) {
    value = (value << 8) | byte;
    bits += 8;
    while (bits >= 5) {
      output += base32Alphabet[(value >>> (bits - 5)) & 31];
      bits -= 5;
    }
  }
  if (bits > 0) output += base32Alphabet[(value << (5 - bits)) & 31];
  return output;
}

export function base32Decode(text) {
  let bits = 0;
  let value = 0;
  const bytes = [];
  for (const character of text.replace(/=+$/, '').toUpperCase()) {
    const index = base32Alphabet.indexOf(character);
    if (index < 0) throw new Error('invalid base32');
    value = (value << 5) | index;
    bits += 5;
    if (bits >= 8) {
      bytes.push((value >>> (bits - 8)) & 255);
      bits -= 8;
    }
  }
  return Buffer.from(bytes);
}

export const newTotpSecret = () => base32Encode(randomBytes(20));

export function totpCode(secret, step) {
  const counter = Buffer.alloc(8);
  counter.writeBigUInt64BE(BigInt(step));
  const digest = createHmac('sha1', base32Decode(secret)).update(counter).digest();
  const offset = digest[digest.length - 1] & 15;
  const binary = digest.readUInt32BE(offset) & 0x7fffffff;
  return String(binary % 1_000_000).padStart(6, '0');
}

export const totpStep = timestamp => Math.floor(timestamp / 30_000);

/**
 * Checks a code against the current step ±1. Returns the matched step, or null.
 * Steps at or before `lastStep` are rejected so a code cannot be replayed.
 */
export function verifyTotp(secret, code, timestamp, lastStep = null) {
  if (!/^\d{6}$/.test(code ?? '')) return null;
  const current = totpStep(timestamp);
  for (const step of [current - 1, current, current + 1]) {
    if (lastStep !== null && step <= lastStep) continue;
    if (timingSafeEqual(Buffer.from(totpCode(secret, step)), Buffer.from(code))) return step;
  }
  return null;
}

export function totpUri({ secret, account, issuer }) {
  const label = encodeURIComponent(`${issuer}:${account}`);
  return `otpauth://totp/${label}?secret=${secret}&issuer=${encodeURIComponent(issuer)}&algorithm=SHA1&digits=6&period=30`;
}

// ---------------------------------------------------------------------------------------------------------------
// Secrets at rest (TOTP seeds, OIDC client secrets): AES-256-GCM with a key from DESK_DATA_KEY.
// ---------------------------------------------------------------------------------------------------------------
export function createSecretBox(keyMaterial) {
  const key = Buffer.from(hkdfSync('sha256', keyMaterial, 'desk-remote', 'data-encryption-v1', 32));
  return {
    seal(plaintext) {
      const iv = randomBytes(12);
      const cipher = createCipheriv('aes-256-gcm', key, iv);
      const sealed = Buffer.concat([cipher.update(plaintext, 'utf8'), cipher.final()]);
      return ['v1', iv.toString('base64url'), sealed.toString('base64url'), cipher.getAuthTag().toString('base64url')].join('.');
    },
    open(value) {
      const [version, iv, sealed, tag] = value.split('.');
      if (version !== 'v1') throw new Error('unknown secret format');
      const decipher = createDecipheriv('aes-256-gcm', key, Buffer.from(iv, 'base64url'));
      decipher.setAuthTag(Buffer.from(tag, 'base64url'));
      return Buffer.concat([decipher.update(Buffer.from(sealed, 'base64url')), decipher.final()]).toString('utf8');
    },
  };
}
