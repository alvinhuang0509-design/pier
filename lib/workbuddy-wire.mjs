/**
 * WorkBuddy (CodeBuddy) upstream wire layer for the Pier bridge.
 *
 * This mirrors the wire contract verified by the installed
 * `dsh-connect-workbuddy` plugin (v5.24.8): WorkBuddy has NO HMAC signing —
 * authentication is a plain `Authorization: Bearer <accessToken>` JWT, plus a
 * set of desktop-client identity headers and a per-request conversation-id
 * triple. Requests are always SSE on the upstream side, even for clients that
 * asked for a non-streaming completion.
 *
 * Scope: read-only on the credential vault; never writes the user's WorkBuddy
 * files. The upstream refresh flow is intentionally NOT implemented — the
 * desktop app / DSH plugin refresh the token; Pier just consumes the current
 * plaintext token from the shared vault.
 */

import { readFile, readdir, stat } from 'node:fs/promises';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { homedir } from 'node:os';
import { randomUUID, createHash, randomBytes } from 'node:crypto';

const HOME = homedir();
const VAULT_DIR = join(HOME, '.dsh', 'workbuddy-vault');
const CN_CHAT_BASE = 'https://copilot.tencent.com';
const GLOBAL_BASE = 'https://www.workbuddy.ai';
const CN_GATEWAY_BASE = 'https://wb.tencentbuddy.com';
const CLIENT_UA = 'CLI/2.63.2 CodeBuddy/2.63.2';
const FALLBACK_SYSTEM_PROMPT = 'You are a helpful assistant.';
export const REQUEST_TIMEOUT_MS = 120_000;

/** CN fallback model roster (from dsh-connect-workbuddy). */
export const FALLBACK_MODELS_CN = Object.freeze([
  { id: 'hy3', name: 'Hy3' },
  { id: 'glm-5v-turbo', name: 'GLM-5v-Turbo' },
  { id: 'glm-5.3', name: 'GLM-5.3' },
  { id: 'glm-5.2', name: 'GLM-5.2' },
  { id: 'glm-5.1', name: 'GLM-5.1' },
  { id: 'minimax-m3', name: 'MiniMax-M3' },
  { id: 'kimi-k3-1', name: 'Kimi-K3' },
  { id: 'kimi-k2.7', name: 'Kimi-K2.7-Code' },
  { id: 'kimi-k2.6', name: 'Kimi-K2.6' },
  { id: 'deepseek-v4-flash', name: 'Deepseek-V4-Flash' },
  { id: 'deepseek-v4-pro', name: 'Deepseek-V4-Pro' },
]);

/** Global fallback model roster (from dsh-connect-workbuddy). */
export const FALLBACK_MODELS_GLOBAL = Object.freeze([
  { id: 'fast-model', name: 'Fast' },
  { id: 'balanced-model', name: 'Balanced' },
  { id: 'primary-model', name: 'Primary' },
  { id: 'deep-model', name: 'Deep' },
  { id: 'deepseek-v4.1-flash', name: 'Deepseek-V4.1-Flash' },
  { id: 'gpt-6-astra', name: 'GPT-6-Astra' },
  { id: 'hy4-preview', name: 'Hy4 preview' },
  { id: 'hy3', name: 'Hy3' },
  { id: 'gpt-5.6-sol', name: 'GPT-5.6-Sol' },
  { id: 'gpt-5.6-terra', name: 'GPT-5.6-Terra' },
  { id: 'gpt-5.6-luna', name: 'GPT-5.6-Luna' },
  { id: 'gpt-5.5', name: 'GPT-5.5' },
  { id: 'gpt-5.4', name: 'GPT-5.4' },
  { id: 'gpt-5.3-codex', name: 'GPT-5.3-Codex' },
  { id: 'gemini-3.5-flash', name: 'Gemini-3.5-Flash' },
  { id: 'glm-5.3', name: 'GLM-5.3' },
  { id: 'glm-5.2', name: 'GLM-5.2' },
  { id: 'kimi-k3', name: 'Kimi-K3' },
  { id: 'kimi-k2.6', name: 'Kimi-K2.6' },
]);

function regionOf(domain) {
  const d = String(domain || '').trim().toLowerCase();
  if (d === 'workbuddy.ai' || d.endsWith('.workbuddy.ai')) return 'global';
  if (d === 'codebuddy.ai' || d.endsWith('.codebuddy.ai')) return 'global';
  return 'cn';
}

function globalBase(domain) {
  const d = String(domain || '').trim().toLowerCase();
  return d === 'codebuddy.ai' || d.endsWith('.codebuddy.ai') ? 'https://www.codebuddy.ai' : GLOBAL_BASE;
}

/** Chat endpoint base, following the credential's own brand domain. */
export function chatBaseOf(credential) {
  return regionOf(credential.domain) === 'global'
    ? globalBase(credential.domain)
    : CN_CHAT_BASE;
}

/** Origin/Referer used by the desktop CLI channel. */
function originOf(credential) {
  return regionOf(credential.domain) === 'global'
    ? globalBase(credential.domain)
    : 'https://www.codebuddy.cn';
}

export function fallbackModelsOf(credential) {
  return regionOf(credential?.domain) === 'global' ? FALLBACK_MODELS_GLOBAL : FALLBACK_MODELS_CN;
}

/** CN fallback for accounts whose live config is unavailable. */
export const FALLBACK_MODELS_LIVE = Object.freeze([
  { id: 'auto', name: 'Auto' },
  { id: 'hy4flash-free', name: 'Hy4 flash (免费)' },
  { id: 'hy4flash', name: 'Hy4 flash' },
  { id: 'hy4std', name: 'Hy4' },
  { id: 'deepseek-v4.1-flash', name: 'DeepSeek-V4.1-Flash' },
  { id: 'glm-5.3-flash', name: 'GLM-5.3-Flash' },
]);

/**
 * Fetch the live model catalog from the WorkBuddy product-config endpoint
 * (`GET {base}/v3/config`) with the desktop app's own User-Agent. Falls back
 * to a small static list when the gateway is unreachable.
 */
export async function fetchWorkBuddyModels(credential) {
  const PRODUCT_UA = 'WorkBuddy/5.8.3 WorkBuddy/5.8.3 CLI/2.161.0';
  try {
    const headers = buildWorkBuddyHeaders(credential);
    headers['User-Agent'] = PRODUCT_UA;
    const resp = await fetch(`${chatBaseOf(credential)}/v3/config`, {
      headers, signal: AbortSignal.timeout(12_000),
    });
    if (!resp.ok) return FALLBACK_MODELS_LIVE;
    const json = await resp.json();
    const models = json?.data?.models || json?.data?.productConfig?.models || [];
    if (!Array.isArray(models) || !models.length) return FALLBACK_MODELS_LIVE;
    return models
      .filter((m) => m && typeof m.id === 'string' && m.id)
      .map((m) => ({ id: m.id, name: String(m.name || m.id), credits: m.credits, isDefault: !!m.isDefault }));
  } catch {
    return FALLBACK_MODELS_LIVE;
  }
}

/** Decode a JWT payload's exp (seconds) without verifying the signature. */
function jwtExpirySec(token) {
  try {
    const jwt = String(token).includes('.') ? String(token) : '';
    const payload = JSON.parse(Buffer.from(jwt.split('.')[1], 'base64url').toString('utf8'));
    return typeof payload.exp === 'number' ? payload.exp : undefined;
  } catch { return undefined; }
}

/**
 * Load the freshest usable WorkBuddy credential from the shared DSH vault.
 * The vault holds plaintext JWTs refreshed by the desktop app / DSH plugin.
 * @returns {Promise<{accessToken, refreshToken, uid, domain, expiresAtMs, source}>}
 */
export async function resolveWorkBuddyCredential({ envOverride = true } = {}) {
  if (envOverride && process.env.WORKBUDDY_TOKEN) {
    const token = process.env.WORKBUDDY_TOKEN.trim();
    return {
      accessToken: token,
      refreshToken: process.env.WORKBUDDY_REFRESH_TOKEN?.trim() || '',
      uid: process.env.WORKBUDDY_UID?.trim() || '',
      domain: process.env.WORKBUDDY_DOMAIN?.trim() || 'www.workbuddy.cn',
      expiresAtMs: (jwtExpirySec(token) || 0) * 1000,
      source: 'env:WORKBUDDY_TOKEN',
    };
  }

  // 凭据库按区域分目录：顶层（旧版）以及 cn/、global/ 子目录（dsh-connect-workbuddy 现行布局）。
  // 递归扫描所有 .json，选 refreshedAtMs 最新且可用的那份。
  const vaultFiles = [];
  async function collect(dir, depth = 0) {
    if (depth > 2) return;
    let entries;
    try { entries = await readdir(dir, { withFileTypes: true }); } catch { return; }
    for (const e of entries) {
      const path = join(dir, e.name);
      if (e.isDirectory()) await collect(path, depth + 1);
      else if (e.isFile() && e.name.endsWith('.json')) vaultFiles.push(path);
    }
  }
  await collect(VAULT_DIR);
  if (!vaultFiles.length) throw new Error('workbuddy: 未找到凭据库（~/.dsh/workbuddy-vault）');

  const candidates = [];
  for (const path of vaultFiles) {
    try {
      if (!(await stat(path)).isFile()) continue;
      const data = JSON.parse(await readFile(path, 'utf8'));
      const token = data?.auth?.accessToken;
      if (typeof token !== 'string' || !token.includes('.')) continue;
      const exp = Number(data.auth.expiresAt) || jwtExpirySec(token) || 0;
      candidates.push({
        accessToken: token,
        refreshToken: typeof data.auth.refreshToken === 'string' ? data.auth.refreshToken : '',
        uid: String(data?.account?.uid || ''),
        domain: String(data?.auth?.domain || 'www.workbuddy.cn'),
        // vault stores expiresAt in seconds; accept ms defensively
        expiresAtMs: exp > 1e12 ? exp : exp * 1000,
        refreshedAtMs: Number(data.refreshedAtMs) || 0,
        source: `vault:${path.slice(VAULT_DIR.length + 1)}`,
      });
    } catch { /* ignore unreadable / malformed vault entries */ }
  }
  if (!candidates.length) throw new Error('workbuddy: 凭据库中没有可用的 accessToken');
  candidates.sort((a, b) => b.refreshedAtMs - a.refreshedAtMs);
  return candidates[0];
}

/** 与 dsh-connect-workbuddy 的 deriveDeviceId 同一算法 */
function deriveDeviceId(uid, purpose, salt) {
  if (!uid || !salt) return '';
  return createHash('sha256')
    .update(`dsh-connect-workbuddy/device/v1\0${salt}\0${purpose}\0${uid}`, 'utf8')
    .digest('hex').slice(0, 36);
}

/** 读取本机设备盐（$DSH_HOME/.workbuddy-device.json 或 ~/.dsh/.workbuddy-device.json） */
function deviceSalt() {
  const candidates = [
    process.env.DSH_HOME && join(process.env.DSH_HOME, '.workbuddy-device.json'),
    join(HOME, '.dsh', '.workbuddy-device.json'),
  ].filter(Boolean);
  for (const path of candidates) {
    try {
      const salt = JSON.parse(readFileSync(path, 'utf8'))?.salt;
      if (typeof salt === 'string' && salt) return salt;
    } catch { /* try next */ }
  }
  // 首次运行（例如新部署的 Mac mini）没有设备盐：按插件同一格式生成并落盘，
  // 之后保持固定，避免每次请求都换身份。
  const target = join(HOME, '.dsh', '.workbuddy-device.json');
  const salt = randomBytes(32).toString('hex');
  try {
    writeFileSync(target, JSON.stringify({ version: 1, salt, createdAt: new Date().toISOString() }), { mode: 0o600 });
    return salt;
  } catch { return ''; }
}

/**
 * Build the exact header set the WorkBuddy chat endpoint expects.
 * Identity triple is freshly generated per request (UUID v4 is accepted by
 * both CN and global gateways; verified by dsh-connect-workbuddy).
 */
export function buildWorkBuddyHeaders(credential) {
  const origin = originOf(credential);
  const conversationId = randomUUID();
  const requestId = randomUUID();
  const messageId = randomUUID();
  const headers = {
    'Accept': 'application/json, text/plain, */*',
    'X-Requested-With': 'XMLHttpRequest',
    'Origin': origin,
    'Referer': `${origin}/`,
    'User-Agent': CLIENT_UA,
    'X-CodeBuddy-Request': '1',
    'Accept-Language': regionOf(credential.domain) === 'global' ? 'en-US' : 'zh-CN',
    'Content-Type': 'application/json',
    'Authorization': `Bearer ${credential.accessToken}`,
    'X-Conversation-ID': conversationId,
    'X-Conversation-Request-ID': requestId,
    'X-Root-Request-ID': requestId,
    'X-Conversation-Message-ID': messageId,
    'X-Agent-Purpose': 'conversation',
    'X-IDE-Name': 'WorkBuddy',
    'X-IDE-Type': 'WorkBuddy',
    'X-IDE-Version': '5.8.3',
    'X-Product': 'WorkBuddy',
    // 新版网关在 chat 路由上要求这两个头（见 dsh-connect-workbuddy commonHeaders）
    'X-Private-Data': 'true',
  };
  const salt = deviceSalt();
  const machine = deriveDeviceId(credential.uid || '', 'machine', salt);
  const session = deriveDeviceId(credential.uid || '', 'session', salt);
  if (machine) headers['X-Machine-ID'] = machine;
  if (session) headers['X-Session-ID'] = session;
  if (credential.uid) headers['X-User-Id'] = credential.uid;
  else headers['X-No-User-Id'] = '1';
  if (credential.domain) headers['X-Domain'] = credential.domain;
  else headers['X-No-Department-Info'] = '1';
  headers['X-No-Enterprise-Id'] = '1';
  return headers;
}

/**
 * Normalize an incoming OpenAI body for the WorkBuddy gateway:
 * force SSE upstream, rename `developer` to `system`, and ensure the first
 * message is a system message (the gateway rejects conversations without one).
 */
export function prepareWorkBuddyBody(rawBody) {
  let body;
  try { body = JSON.parse(rawBody || '{}'); } catch { body = {}; }
  if (typeof body !== 'object' || body === null || Array.isArray(body)) body = {};
  body.stream = true;
  const messages = Array.isArray(body.messages) ? body.messages : [];
  for (const m of messages) {
    if (m && typeof m === 'object' && m.role === 'developer') m.role = 'system';
  }
  const head = messages[0];
  if (!head || typeof head !== 'object' || String(head.role || '').toLowerCase() !== 'system') {
    messages.unshift({ role: 'system', content: FALLBACK_SYSTEM_PROMPT });
  }
  body.messages = messages;
  return JSON.stringify(body);
}

/** Send one chat request; returns the raw SSE Response on success. */
export async function chatStream(credential, bodyJson, signal) {
  const url = `${chatBaseOf(credential)}/v2/chat/completions`;
  const response = await fetch(url, {
    method: 'POST',
    headers: buildWorkBuddyHeaders(credential),
    body: bodyJson,
    ...(signal ? { signal } : {}),
  });
  return response;
}

export { CN_GATEWAY_BASE };
