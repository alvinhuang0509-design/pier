#!/usr/bin/env node
/**
 * 一次性导入 TeleAgent safeStorage 主密钥到 0600 密钥文件。
 *
 * 背景：登录钥匙串里的主密钥（service 'TeleAgent Safe Storage'）只在
 * 「屏幕解锁且有人能点授权弹窗」时可读；launchd/无人值守场景下
 * `security find-generic-password` 会挂起 20 秒后被超时杀掉。
 *
 * 但这个主密钥是静态的——它不随 token 每日轮换。所以只需要成功读它
 * 一次，把它写进一个 0600 的文件；之后桥接进程（lib/credential-app.mjs）
 * 通过 TELEAGENT_SAFE_STORAGE_PASSWORD_FILE 直接读文件解密最新的
 * token.json，永远不再碰钥匙串。
 *
 * 用法（在你自己的 Terminal 里跑一次，弹窗时点「始终允许」）：
 *   node bin/import-safe-storage-key.mjs                 # 默认 ~/.config/cowbell/safe-storage.key
 *   node bin/import-safe-storage-key.mjs --out /path/to/key
 *   KEYCHAIN_SERVICE='TeleAgent Safe Storage' node bin/import-safe-storage-key.mjs
 *
 * 然后在 launchd plist / 环境里设置：
 *   TELEAGENT_SAFE_STORAGE_PASSWORD_FILE=<那个文件路径>
 */

import { execFile } from 'node:child_process';
import { chmod, mkdir, readFile, writeFile, stat, unlink } from 'node:fs/promises';
import { homedir } from 'node:os';
import { dirname, resolve } from 'node:path';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);

const args = process.argv.slice(2);
let outPath = null;
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--out' && args[i + 1]) { outPath = resolve(args[i + 1]); i++; }
  else if (args[i] === '-h' || args[i] === '--help') {
    console.log('用法: node bin/import-safe-storage-key.mjs [--out <file>]');
    process.exit(0);
  }
}
const target = outPath || resolve(homedir(), '.config/cowbell/safe-storage.key');
const service = process.env.KEYCHAIN_SERVICE || 'TeleAgent Safe Storage';
const timeoutMs = Number(process.env.KEYCHAIN_TIMEOUT_MS) || 60_000; // 交互弹窗需要时间，比运行时长

function redact(s) { return typeof s === 'string' && s.length > 0 ? `<${s.length} chars>` : String(s); }

let password;
try {
  password = process.env.TELEAGENT_SAFE_STORAGE_PASSWORD || undefined;
  if (!password) {
    const { stdout } = await execFileAsync(
      'security',
      ['find-generic-password', '-s', service, '-w'],
      { timeout: timeoutMs },
    );
    password = stdout.replace(/\r?\n$/, '');
  }
} catch (err) {
  console.error(`[import-key] 读取钥匙串失败（service=${service}）：`);
  console.error(`  err=${err.message}`);
  if (typeof err.code === 'number') console.error(`  exitCode=${err.code}`);
  if (err.killed) console.error('  被超时 kill —— 弹窗无人点击时会出现；请在真实 Terminal 里重试并点「始终允许」。');
  process.exit(1);
}
if (!password) {
  console.error('[import-key] 钥匙串返回空值');
  process.exit(1);
}

await mkdir(dirname(target), { recursive: true });

// 若已有同内容文件则幂等跳过；不同内容则拒绝覆盖，避免误删旧密钥。
let existing = null;
try {
  existing = (await readFile(target, 'utf8')).replace(/\r?\n$/, '');
} catch { /* 尚不存在 */ }
if (existing != null) {
  if (existing === password) {
    console.log(`[import-key] ${target} 已是相同密钥，无需改动。`);
  } else {
    console.error(`[import-key] ${target} 已存在但内容不同。请先手动确认旧文件是否还需要（rm 后重跑）。`);
    process.exit(1);
  }
} else {
  await writeFile(target, password, { mode: 0o600 });
  await chmod(target, 0o600); // 防御 umask
}

// 自检：确认 0600 且可读回来。
const st = await stat(target);
if ((st.mode & 0o777) !== 0o600) {
  await chmod(target, 0o600);
}
const roundTrip = (await readFile(target, 'utf8')).replace(/\r?\n$/, '');
if (roundTrip !== password) {
  await unlink(target).catch(() => {});
  console.error('[import-key] 自检失败：写出的文件读回不匹配，已删除。');
  process.exit(1);
}

console.log(`[import-key] 已写入 ${target}（0600，${redact(password)}）。`);
console.log(`[import-key] 在 launchd plist / 环境中设置：`);
console.log(`[import-key]   TELEAGENT_SAFE_STORAGE_PASSWORD_FILE=${target}`);
console.log('[import-key] 之后桥接进程启动即自动解密最新 token.json，不再访问钥匙串。');
