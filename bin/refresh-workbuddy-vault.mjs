#!/usr/bin/env node
/**
 * 从 WorkBuddy 桌面端的实时登录态解密出最新 token，写回 DSH 凭据库。
 *
 * 背景：WorkBuddy 桌面端每天自动刷新 accessToken，但 DSH 插件的明文 vault
 * 只有在插件刷新时才更新；如果桌面端刷新了而 vault 没跟上，旧 token 会被
 * 上游网关以 401 拒绝。本脚本把 live 状态同步回 vault，无需重新登录。
 *
 * 用法：
 *   node bin/refresh-workbuddy-vault.mjs           # 写回 vault
 *   node bin/refresh-workbuddy-vault.mjs --dry-run # 只解密校验，不写盘
 *
 * 只读桌面端加密文件，不修改 WorkBuddy.app；token 不打印、不落日志。
 */

import { execFile } from 'node:child_process';
import { createDecipheriv, createHash } from 'node:crypto';
import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);
const HOME = homedir();
const AUTH_FILE = join(HOME, 'Library/Application Support/CodeBuddyExtension/Data/Public/auth/workbuddy-desktop.info');
const ELECTRON = '/Applications/WorkBuddy.app/Contents/MacOS/Electron';
const VAULT_DIR = join(HOME, '.dsh/workbuddy-vault/cn');

const AAD_DOMAIN = Buffer.from('WB-AAD\0', 'ascii');
const u32 = (n) => { const b = Buffer.allocUnsafe(4); b.writeUInt32BE(n); return b; };
const lp = (s) => { const b = Buffer.from(s, 'utf8'); return Buffer.concat([u32(b.length), b]); };

function fieldAad(keyId, suite) {
  return Buffer.concat([
    AAD_DOMAIN, Buffer.from([1]), lp('WBEV1'), lp('sym-v1'),
    u32(suite), lp(keyId), Buffer.from([2]), Buffer.from([0]), Buffer.from([0]),
  ]);
}

function openEncryptedField(field, key) {
  const env = JSON.parse(Buffer.from(field.envelope, 'base64').toString('utf8'));
  const { suite, keyId, nonce, authTag, ciphertext } = env;
  const expectedKeyId = createHash('sha256').update(key).digest('hex').slice(0, 16);
  if (keyId !== expectedKeyId) throw new Error(`envelope keyId ${keyId} 与可用密钥 ${expectedKeyId} 不匹配`);
  const decipher = createDecipheriv('aes-256-gcm', key, Buffer.from(nonce, 'base64'), { authTagLength: 16 });
  decipher.setAAD(fieldAad(keyId, suite));
  decipher.setAuthTag(Buffer.from(authTag, 'base64'));
  return Buffer.concat([decipher.update(Buffer.from(ciphertext, 'base64')), decipher.final()]).toString('utf8');
}

async function main() {
  const dryRun = process.argv.includes('--dry-run');
  const raw = await readFile(AUTH_FILE, 'utf8');
  const live = JSON.parse(raw);
  const auth = live.auth || {};
  if (!auth.accessToken?.$wbEncrypted) throw new Error('登录态里没有加密的 accessToken，请先在 WorkBuddy 桌面端登录');

  // Electron 的原生模块返回构建期常量载荷；密钥 = sha256(payload.atRestSecretKey 字符串)
  const { stdout } = await execFileAsync(ELECTRON, [
    '-e',
    "try{process.stdout.write(process._linkedBinding('electron_browser_workbuddy_storage').loggerGet())}catch(e){process.exitCode=3;process.stderr.write(String(e&&e.message||e))}",
  ], { env: { ...process.env, ELECTRON_RUN_AS_NODE: '1' }, timeout: 10000, maxBuffer: 1048576 });
  const payload = JSON.parse(stdout.trim());
  if (typeof payload.atRestSecretKey !== 'string' || !payload.atRestSecretKey) {
    throw new Error('无法从 WorkBuddy 获取 at-rest 密钥');
  }
  const key = createHash('sha256').update(payload.atRestSecretKey, 'utf8').digest();

  const accessToken = openEncryptedField(auth.accessToken, key);
  const refreshToken = auth.refreshToken?.$wbEncrypted ? openEncryptedField(auth.refreshToken, key) : '';
  if (!accessToken.includes('.')) throw new Error('解密出的 accessToken 不是 JWT');

  // 找出与当前登录账号匹配的 vault 文件；没有就新建一个
  const accountId = createHash('sha256').update(accessToken).digest('hex').slice(0, 32);
  let target = null;
  try {
    const { readdir } = await import('node:fs/promises');
    for (const name of await readdir(VAULT_DIR)) {
      if (!name.endsWith('.json')) continue;
      const path = join(VAULT_DIR, name);
      try {
        const d = JSON.parse(await readFile(path, 'utf8'));
        if (d?.account?.uid === live.account?.uid || d?.accountId === live.account?.uid) { target = path; break; }
        if (d?.auth?.accessToken === accessToken) { target = path; break; }
        if (!target) target = path; // 兜底：覆盖同区域现有的第一份
      } catch { /* skip */ }
    }
  } catch { /* 目录不存在，下面创建 */ }
  target ||= join(VAULT_DIR, `${accountId}.json`);

  const expiresAtSec = auth.expiresAt > 1e12 ? Math.floor(auth.expiresAt / 1000) : Math.floor(auth.expiresAt || 0);
  const refreshExpiresAtSec = auth.refreshExpiresAt > 1e12
    ? Math.floor(auth.refreshExpiresAt / 1000) : Math.floor(auth.refreshExpiresAt || 0);
  const vault = {
    version: 1,
    accountId: String(live.account?.uid || accountId),
    refreshedAtMs: Date.now(),
    auth: {
      accessToken,
      refreshToken,
      expiresAt: expiresAtSec,
      refreshExpiresAt: refreshExpiresAtSec,
      lastRefreshTime: auth.lastRefreshTime > 1e12 ? Math.floor(auth.lastRefreshTime / 1000) : (auth.lastRefreshTime || 0),
      domain: auth.domain || 'www.workbuddy.cn',
    },
    account: live.account || {},
  };

  if (!dryRun) {
    await mkdir(VAULT_DIR, { recursive: true, mode: 0o700 });
    await writeFile(target, JSON.stringify(vault, null, 2), { mode: 0o600 });
  }
  console.log(`WorkBuddy 凭据已${dryRun ? '校验（dry-run，未写入）' : '同步到 vault'}:`);
  console.log('  vault  :', target.slice(HOME.length + 1));
  console.log('  domain :', vault.auth.domain);
  console.log('  token  : JWT', accessToken.length, '字符');
  console.log('  expires:', expiresAtSec ? new Date(expiresAtSec * 1000).toISOString() : '未知');
}

main().catch((e) => { console.error('刷新失败:', e.message); process.exit(1); });
