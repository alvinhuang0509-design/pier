/**
 * Smoke test: credential parsing + HTTP surface (no real upstream call).
 * Run: node tests/smoke.test.mjs
 */
import { strict as assert } from 'node:assert';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { parseRefs, tokenExpiresAtMs } from '../lib/credential-store.mjs';

const root = dirname(dirname(fileURLToPath(import.meta.url)));

// --- parseRefs: scalars, quoted JSON, ignored records section
const yaml = `
version: 3
records:
  some/thing:
    kind: test
refs:
  TELEAGENT_INSTALL_ID: 11111111-2222-3333-4444-555555555555
  TELEAGENT_DEVICE_ID: deadbeefcafe
  TELEAGENT_ACCOUNT_TEST0001: '{"token":"TESTTEN:eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjE3OTkyMjE3OTB9.c2ln","device_id":"deadbeefcafe","install_id":"11111111-2222-3333-4444-555555555555"}'
  OTHER_REF: "plain"
`;
const refs = parseRefs(yaml);
assert.equal(refs.TELEAGENT_INSTALL_ID, '11111111-2222-3333-4444-555555555555');
assert.equal(refs.OTHER_REF, 'plain');
assert.ok(JSON.parse(refs.TELEAGENT_ACCOUNT_TEST0001).token.startsWith('TESTTEN:'));

// --- JWT expiry decode
const exp = tokenExpiresAtMs('t:eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjE3OTkyMjE3OTB9.c2ln');
assert.equal(exp, 1799221790000);

// --- server HTTP surface, using a synthetic token so no store is needed
const home = mkdtempSync(join(tmpdir(), 'pier-smoke-'));
const port = 18642 + Math.floor(Math.random() * 500);
const child = spawn(process.execPath, [join(root, 'server.mjs'), '--port', String(port), '--api-key', 'k'], {
  env: {
    HOME: home, PATH: process.env.PATH, PROVIDER: 'teleagent',
    TELEAGENT_TOKEN: 't:a.b.c',
    TELEAGENT_INSTALL_ID: 'test-install',
    // 隔离本机桌面端凭据，保证测试确定性走 env 回退链
    TELEAGENT_DATA_DIR: '/nonexistent-teleagent-test-dir',
    TELEAGENT_KEYCHAIN_SERVICE: 'nonexistent-test-service',
    // 也不要读到本机真实的主密钥文件
    TELEAGENT_SAFE_STORAGE_PASSWORD_FILE: '/nonexistent-teleagent-test-key',
    TELEAGENT_SAFE_STORAGE_PASSWORD: '',
  },
  stdio: ['ignore', 'pipe', 'pipe'],
});
let log = '';
child.stdout.on('data', (d) => { log += d; });
child.stderr.on('data', (d) => { log += d; });

const base = `http://127.0.0.1:${port}`;
async function waitReady() {
  for (let i = 0; i < 40; i++) {
    try { const r = await fetch(`${base}/healthz`); if (r.ok) return; } catch { /* retry */ }
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error(`server not ready:\n${log}`);
}

try {
  await waitReady();

  const noAuth = await fetch(`${base}/v1/models`);
  assert.equal(noAuth.status, 401);

  const ok = await fetch(`${base}/v1/models`, { headers: { Authorization: 'Bearer k' } });
  assert.equal(ok.status, 200);
  const models = await ok.json();
  assert.deepEqual(models.data.map((m) => m.id), ['chat-nano', 'chat-lite', 'chat-pro']);

  const health = await (await fetch(`${base}/healthz`)).json();
  assert.equal(health.status, 'ok');
  assert.equal(health.credential.source, 'env:TELEAGENT_TOKEN');

  const bad = await fetch(`${base}/v1/chat/completions`, {
    method: 'POST', headers: { Authorization: 'Bearer k', 'Content-Type': 'application/json' },
    body: 'not json',
  });
  assert.equal(bad.status, 400);

  // --- /admin/stats：需鉴权；结构稳定；不泄漏任何凭据字节
  const statsNoAuth = await fetch(`${base}/admin/stats`);
  assert.equal(statsNoAuth.status, 401);
  const statsRes = await fetch(`${base}/admin/stats`, { headers: { Authorization: 'Bearer k' } });
  assert.equal(statsRes.status, 200);
  const stats = await statsRes.json();
  assert.equal(stats.status, 'ok');
  assert.equal(stats.rate.concurrency, 1);
  assert.equal(stats.rate.min_interval_ms, 1500);
  assert.equal(stats.default_model, 'chat-pro');
  assert.equal(stats.credential.source, 'env:TELEAGENT_TOKEN');
  assert.equal(typeof stats.uptime_ms, 'number');
  assert.deepEqual(stats.requests, { total: 0, errors: 0, pending: 0 });
  assert.ok(Array.isArray(stats.recent) && stats.recent.length === 0);
  assert.ok(!JSON.stringify(stats).includes('t:a.b.c'), 'stats 不应泄漏 token');
  assert.equal(stats.api_key, 'required');

  console.log('smoke ok');
} finally {
  child.kill();
  rmSync(home, { recursive: true, force: true });
}
