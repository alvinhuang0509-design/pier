/**
 * Standalone TeleAgent credential loader.
 *
 * Reads the SAME store the `dsh-connect-teleagent` (and legacy
 * `dsh-codearts-auth`) DSH plugin uses: `~/.dsh/.credentials.yaml`.
 * No DSH host packages are required — the YAML subset used by the
 * `refs:` map is parsed with a line scanner (values are scalars or
 * single-line quoted JSON).
 *
 * Resolution order:
 *   1. TeleAgent 桌面端自身的凭据（~/.local/share/TeleAgent/users/<u>/app-auth/token.json，
 *      用登录钥匙串主密钥解密）—— 只要桌面端登录着，token 由它自动刷新，无需手工粘贴
 *   2. `TELEAGENT_ACCOUNT_<HEX>` refs — full JSON {token, device_id, install_id}
 *   3. `TELEAGENT_ACCESS_TOKEN` + `TELEAGENT_DEVICE_ID` + `TELEAGENT_INSTALL_ID`
 *
 * install_id 不随桌面端凭据落盘，仍取配置/env；它是稳定的安装标识，配一次长期复用。
 *
 * Env overrides (checked first, useful for headless setups):
 *   TELEAGENT_TOKEN      full X-Token (`<tenant>:<JWT>`)
 *   TELEAGENT_DEVICE_ID  optional
 *   TELEAGENT_INSTALL_ID optional but STRONGLY recommended (stable identity
 *                        avoids risk-control flags; never change it casually)
 */

import { readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { homedir } from 'node:os';
import { readAppCredential } from './credential-app.mjs';

const CRED_FILE = join(homedir(), '.dsh', '.credentials.yaml');

/** Parse the `refs:` map of the credentials YAML (scalar / single-line values). */
export function parseRefs(text) {
  const refs = {};
  let inRefs = false;
  for (const raw of text.split(/\r?\n/)) {
    if (/^\S/.test(raw)) { inRefs = /^refs\s*:/.test(raw); continue; }
    if (!inRefs) continue;
    const m = raw.match(/^\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.*)$/);
    if (!m) continue;
    let value = m[2].trim();
    // strip outer quotes (single or double), preserve inner content
    if (value.length >= 2 && ((value[0] === "'" && value.at(-1) === "'") || (value[0] === '"' && value.at(-1) === '"'))) {
      const q = value[0];
      value = value.slice(1, -1);
      if (q === "'") value = value.replaceAll("''", "'");
      else value = value.replaceAll('\\"', '"');
    }
    refs[m[1]] = value;
  }
  return refs;
}

/** JWT expiry (ms) of a `<tenant>:<JWT>` token, or undefined if unparseable. */
export function tokenExpiresAtMs(token) {
  try {
    const jwt = token.includes(':') ? token.split(':').slice(1).join(':') : token;
    const payload = JSON.parse(Buffer.from(jwt.split('.')[1], 'base64url').toString('utf8'));
    return typeof payload.exp === 'number' ? payload.exp * 1000 : undefined;
  } catch { return undefined; }
}

function parseAccountJson(text) {
  try {
    const obj = JSON.parse(text);
    if (typeof obj?.token === 'string' && obj.token.includes('.')) return obj;
  } catch { /* not JSON */ }
  return undefined;
}

/**
 * Load all available TeleAgent credentials (env first, then the YAML store).
 * @returns {Promise<Array<{token, device_id?, install_id?, source}>>}
 */
export async function loadCredentials() {
  const found = [];

  const envToken = process.env.TELEAGENT_TOKEN?.trim();
  if (envToken && envToken.includes('.')) {
    found.push({
      token: envToken,
      device_id: process.env.TELEAGENT_DEVICE_ID?.trim() || undefined,
      install_id: process.env.TELEAGENT_INSTALL_ID?.trim() || undefined,
      source: 'env:TELEAGENT_TOKEN',
    });
  }

  let text;
  try { text = await readFile(CRED_FILE, 'utf8'); } catch { return found; }
  const refs = parseRefs(text);

  // Full account records first (they carry install_id + device_id together).
  for (const [name, value] of Object.entries(refs)) {
    if (!/^TELEAGENT_ACCOUNT_[0-9A-Fa-f]+$/.test(name)) continue;
    const acct = parseAccountJson(value);
    if (acct) found.push({ ...acct, source: `ref:${name}` });
  }

  // Fallback refs.
  const token = refs.TELEAGENT_ACCESS_TOKEN?.trim();
  if (token && token.includes('.') && !found.some((c) => c.token === token)) {
    found.push({
      token,
      device_id: refs.TELEAGENT_DEVICE_ID,
      install_id: refs.TELEAGENT_INSTALL_ID,
      source: 'ref:TELEAGENT_ACCESS_TOKEN',
    });
  }
  return found;
}

/**
 * Pick the credential to use.
 *
 * 顺序：桌面端 token.json（最新、自动刷新）→ 配置/env 中的账号记录 → 环境变量。
 * 只在前一项缺失/过期/缺 install_id 时才回退，正常运行时用户完全不需要干预。
 * @returns {Promise<{credential, expiresAtMs?}>}
 */
export async function resolveCredential() {
  const candidates = await loadCredentials();

  let app;
  try { app = await readAppCredential(); } catch { app = undefined; }

  const installId = process.env.TELEAGENT_INSTALL_ID?.trim()
    || candidates.map((c) => c.install_id).find(Boolean);
  const deviceId = process.env.TELEAGENT_DEVICE_ID?.trim()
    || candidates.map((c) => c.device_id).find(Boolean);

  const pool = [];
  if (app && installId) {
    pool.push({
      token: app.token,
      install_id: installId,
      device_id: deviceId,
      source: app.source,
      expiresAtMs: app.expiresAtMs,
      generation: app.generation,
      issuedAtMs: app.issuedAtMs,
    });
  }
  pool.push(...candidates.filter((c) => c.install_id || installId));

  if (pool.length === 0) {
    if (app) {
      throw new Error(
        '已从 TeleAgent 桌面端拿到 token，但缺少 install_id（v1 签名必需）。'
        + '请在客服端设置一次 TELEAGENT_INSTALL_ID（稳定安装标识，长期复用），'
        + '或在 ~/.dsh/.credentials.yaml 中保留已有的 TELEAGENT_ACCOUNT_<HEX> 记录。',
      );
    }
    throw new Error(
      '未找到 TeleAgent 凭据。请确认 TeleAgent 桌面端已登录（本服务会自动读取它的 token.json），'
      + '或设置环境变量 TELEAGENT_TOKEN / TELEAGENT_DEVICE_ID / TELEAGENT_INSTALL_ID。',
    );
  }

  const now = Date.now();
  const expiryOf = (c) => c.expiresAtMs ?? tokenExpiresAtMs(c.token);
  const fresh = pool.find((c) => {
    const exp = expiryOf(c);
    return exp === undefined || exp > now;
  });
  const credential = fresh ?? pool[0];
  return { credential, expiresAtMs: expiryOf(credential) };
}
