/**
 * 从 TeleAgent 桌面端自己的持久化存储里读取「当前»凭据。
 *
 * 桌面端把账号令牌写在自己的用户数据目录：
 *   ~/.local/share/TeleAgent/users/<user>/app-auth/token.json
 * 字段为 Electron safeStorage 兼容格式：
 *   { version: 1, encrypted: true, scheme: 'safe_storage',
 *     encryptedToken: 'v10' + base64(...), encryptedMeta: 'v10' + base64(...) }
 *
 * 解密方式（本机 macOS 实测验证，2026-12-09）：
 *   key  = PBKDF2-HMAC-SHA1(password = 钥匙串里的主密钥, salt = 'saltysalt', 1003 次, 16 字节)
 *   blob = base64 解码 → 去掉 'v10' 前缀 → AES-128-CBC(key, IV = 16 个空格) → PKCS7 去填充 → UTF-8
 *
 * 主密钥存放在登录钥匙串（service 'TeleAgent Safe Storage'），
 * 用 `security find-generic-password -s <service> -w` 可无交互读取（同一登录会话）。
 *
 * 由此本服务不需要用户手动粘贴 token：只要 TeleAgent 桌面端登录着，
 * 它自己会刷新凭据（token 约 7 天轮换一次），我们每次启动/过期前重新读取即可。
 * installId 不落盘（不在此文件里），仍需一次性配置 —— 见 resolveCredential()。
 */

import { execFile } from 'node:child_process';
import { createDecipheriv, pbkdf2Sync } from 'node:crypto';
import { readFile, readdir, stat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);

export const DEFAULT_KEYCHAIN_SERVICE = 'TeleAgent Safe Storage';
const SALT = Buffer.from('saltysalt', 'utf8');
const ITERATIONS = 1003;
const KEY_LEN = 16;
const IV = Buffer.alloc(16, 0x20); // Chromium OSCrypt: 16 个空格

const DATA_ROOTS = [
  join(homedir(), '.local', 'share', 'TeleAgent'),
  join(homedir(), 'Library', 'Application Support', 'TeleAgent'),
];

/** 解密一段 'v10' 开头的 safeStorage blob。 */
export function decryptSafeStorage(blob, key) {
  const raw = Buffer.from(String(blob), 'base64');
  if (raw.subarray(0, 3).toString('latin1') !== 'v10') {
    throw new Error('not a v10 safeStorage blob');
  }
  const decipher = createDecipheriv('aes-128-cbc', key, IV);
  const plain = Buffer.concat([decipher.update(raw.subarray(3)), decipher.final()]);
  return plain.toString('utf8');
}

/** 由钥匙串主密钥派生 AES key。 */
export function deriveKey(password) {
  return pbkdf2Sync(Buffer.from(String(password), 'utf8'), SALT, ITERATIONS, KEY_LEN, 'sha1');
}

let cachedPassword;

/**
 * 读取 safeStorage 主密钥（失败返回 undefined，绝不打印内容）。
 *
 * 优先级：
 *   1. TELEAGENT_SAFE_STORAGE_PASSWORD_FILE —— 一次性导入的 0600 密钥文件
 *      （用 bin/import-safe-storage-key.mjs 生成）。主密钥是静态的、
 *      不随 token 轮换，导入一次即可永久脱离钥匙串，无人值守首选。
 *   2. TELEAGENT_SAFE_STORAGE_PASSWORD —— 环境变量直接给值。
 *   3. 登录钥匙串 `security find-generic-password` —— 仅在屏幕解锁
 *      且有人能点授权弹窗时可用（无头/launchd 下会挂起直至超时）。
 *
 * 读到的值缓存在内存里；token.json 每次变化都会用同一主密钥重新解密。
 */
export async function readKeychainPassword(service = process.env.TELEAGENT_KEYCHAIN_SERVICE || DEFAULT_KEYCHAIN_SERVICE) {
  if (cachedPassword) return cachedPassword;

  const keyFile = process.env.TELEAGENT_SAFE_STORAGE_PASSWORD_FILE;
  if (keyFile) {
    try {
      const pw = (await readFile(keyFile, 'utf8')).replace(/\r?\n+$/, '');
      if (pw.length > 0) { cachedPassword = pw; return cachedPassword; }
    } catch (err) {
      // 配置了密钥文件却读不到（不存在/权限），继续回退；不打印文件内容。
      console.error(`[credential-app] 无法读取 TELEAGENT_SAFE_STORAGE_PASSWORD_FILE（${err.code || err.message}），回退`);
    }
  }

  const fromEnv = process.env.TELEAGENT_SAFE_STORAGE_PASSWORD;
  if (fromEnv) { cachedPassword = fromEnv; return cachedPassword; }

  try {
    const { stdout } = await execFileAsync(
      'security',
      ['find-generic-password', '-s', service, '-w'],
      { timeout: Number(process.env.TELEAGENT_KEYCHAIN_TIMEOUT_MS) || 20_000 },
    );
    const pw = stdout.replace(/\r?\n$/, '');
    if (pw.length > 0) { cachedPassword = pw; return cachedPassword; }
  } catch { /* 未授权/超时/无该项，都回退 */ }
  return undefined;
}

/** 找到最新的 app-auth/token.json。 */
export async function findTokenFile(root = process.env.TELEAGENT_DATA_DIR) {
  const roots = root ? [root] : DATA_ROOTS;
  const hits = [];
  for (const base of roots) {
    let users;
    try { users = await readdir(join(base, 'users')); } catch { continue; }
    for (const user of users) {
      const file = join(base, 'users', user, 'app-auth', 'token.json');
      try {
        const st = await stat(file);
        if (st.isFile()) hits.push({ file, mtimeMs: st.mtimeMs, user });
      } catch { /* 没有这个用户 */ }
    }
  }
  hits.sort((a, b) => b.mtimeMs - a.mtimeMs);
  return hits[0];
}

function looksLikeToken(token) {
  return typeof token === 'string' && /^[A-Za-z0-9_-]{1,64}:[\w-]+\.[\w-]+\.[\w-]+$/.test(token.trim());
}

const cache = new Map(); // file -> { mtimeMs, value }

/**
 * 读取桌面端当前的账号凭据。
 * @returns {Promise<{token: string, expiresAtMs?: number, issuedAtMs?: number,
 *                    generation?: number, source: string, tokenFile: string} | undefined>}
 */
export async function readAppCredential({ service, dataDir } = {}) {
  const hit = await findTokenFile(dataDir);
  if (!hit) return undefined;

  const cached = cache.get(hit.file);
  if (cached && cached.mtimeMs === hit.mtimeMs) return cached.value;

  let doc;
  try { doc = JSON.parse(await readFile(hit.file, 'utf8')); } catch { return undefined; }
  if (!doc?.encryptedToken) return undefined;

  const password = await readKeychainPassword(service);
  if (!password) return undefined;

  let token;
  let meta;
  try {
    const key = deriveKey(password);
    token = decryptSafeStorage(doc.encryptedToken, key).trim();
    if (doc.encryptedMeta) {
      try { meta = JSON.parse(decryptSafeStorage(doc.encryptedMeta, key)); } catch { meta = undefined; }
    }
  } catch {
    return undefined;
  }
  if (!looksLikeToken(token)) return undefined;

  const value = {
    token,
    expiresAtMs: Number.isFinite(meta?.tokenExpiresAt) ? Number(meta.tokenExpiresAt) : undefined,
    issuedAtMs: Number.isFinite(meta?.tokenIssuedAt) ? Number(meta.tokenIssuedAt) : undefined,
    generation: Number.isFinite(meta?.generation) ? Number(meta.generation) : undefined,
    source: 'app:token.json',
    tokenFile: hit.file,
  };
  cache.set(hit.file, { mtimeMs: hit.mtimeMs, value });
  return value;
}
