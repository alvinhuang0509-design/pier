#!/usr/bin/env node
/**
 * 用 vault 里未过期的 refreshToken 向 WorkBuddy 网关换取新的 accessToken，
 * 写回 vault。适用于 token 已被网关作废（连 /v3/config 都 401）但 refreshToken
 * 仍有效的场景，全程 SSH 可完成，无需在桌面端重新登录。
 *
 * 用法：
 *   node bin/refresh-workbuddy-token.mjs --dry-run   # 只换 token，不写盘
 *   node bin/refresh-workbuddy-token.mjs             # 写回 vault
 *
 * 不打印 token 原文。
 */
import { readFile, readdir, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { homedir } from 'node:os';
import { resolveWorkBuddyCredential, chatBaseOf } from '../lib/workbuddy-wire.mjs';

const HOME = homedir();
const VAULT_DIR = join(HOME, '.dsh', 'workbuddy-vault');

async function findVaultFile(source) {
  const rel = source.replace(/^vault:/, '');
  const direct = join(VAULT_DIR, rel);
  try { await readFile(direct); return direct; } catch { /* fall through */ }
  async function scan(dir, depth = 0) {
    if (depth > 2) return null;
    let entries;
    try { entries = await readdir(dir, { withFileTypes: true }); } catch { return null; }
    for (const e of entries) {
      const p = join(dir, e.name);
      if (e.isDirectory()) { const r = await scan(p, depth + 1); if (r) return r; }
      else if (e.isFile() && e.name.endsWith('.json')) {
        try {
          const d = JSON.parse(await readFile(p, 'utf8'));
          if (d?.auth?.accessToken) return p;
        } catch { /* skip */ }
      }
    }
    return null;
  }
  return scan(VAULT_DIR);
}

async function main() {
  const dryRun = process.argv.includes('--dry-run');
  const cred = await resolveWorkBuddyCredential();
  if (!cred.refreshToken) throw new Error('vault 里没有 refreshToken，无法自动续期，请在桌面端重新登录');
  const file = await findVaultFile(cred.source);
  if (!file) throw new Error('找不到 vault 文件: ' + cred.source);

  const base = chatBaseOf(cred);
  const origin = 'https://www.codebuddy.cn';
  const resp = await fetch(`${base}/v2/plugin/auth/token/refresh`, {
    method: 'POST',
    headers: {
      'Accept': 'application/json, text/plain, */*',
      'X-Requested-With': 'XMLHttpRequest',
      'Origin': origin,
      'Referer': `${origin}/`,
      'User-Agent': 'CLI/2.63.2 CodeBuddy/2.63.2',
      'X-Refresh-Token': cred.refreshToken,
      'X-Auth-Refresh-Source': 'workbuddy',
    },
    signal: AbortSignal.timeout(30000),
  });
  const text = await resp.text();
  let env;
  try { env = JSON.parse(text); } catch {
    throw new Error(`refresh 端点返回非 JSON (HTTP ${resp.status}): ${text.slice(0, 160)}`);
  }
  if (!resp.ok || env.code !== 0) {
    throw new Error(`refresh 失败 (HTTP ${resp.status}, code=${env.code}, msg=${env.msg || env.message || ''})`);
  }
  const data = env.data || {};
  const accessToken = data.accessToken;
  if (typeof accessToken !== 'string' || !accessToken.includes('.')) {
    throw new Error('refresh 响应里没有有效的 accessToken');
  }

  const vault = JSON.parse(await readFile(file, 'utf8'));
  const nowSec = Math.floor(Date.now() / 1000);
  const expiresIn = Number(data.expiresIn) || 2419200;
  const refreshExpiresIn = Number(data.refreshExpiresIn) || 2591999;
  vault.auth = {
    ...(vault.auth || {}),
    accessToken,
    refreshToken: typeof data.refreshToken === 'string' && data.refreshToken ? data.refreshToken : cred.refreshToken,
    expiresAt: nowSec + expiresIn,
    refreshExpiresAt: nowSec + refreshExpiresIn,
    lastRefreshTime: nowSec,
    domain: typeof data.domain === 'string' && data.domain ? data.domain : (vault.auth?.domain || cred.domain),
  };
  vault.refreshedAtMs = Date.now();

  if (!dryRun) await writeFile(file, JSON.stringify(vault, null, 2), { mode: 0o600 });

  console.log(`token 已${dryRun ? '换取（dry-run，未写盘）' : '刷新并写入 vault'}:`);
  console.log('  vault  :', file.slice(HOME.length + 1));
  console.log('  domain :', vault.auth.domain);
  console.log('  token  : JWT', accessToken.length, '字符');
  console.log('  expires:', new Date(vault.auth.expiresAt * 1000).toISOString());
}

main().catch((e) => { console.error('刷新失败:', e.message); process.exit(1); });
