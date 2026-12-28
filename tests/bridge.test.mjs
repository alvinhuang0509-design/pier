import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, chmodSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

const root = join(import.meta.dirname, '..');
const messages = [{ role: 'user', content: 'private-prompt' }];
const bridgeKey = 'local-bridge-fixture';
const headers = { Authorization: 'Bearer ' + bridgeKey, 'Content-Type': 'application/json' };

async function start(t, { provider = 'chatgpt', key = 'fixture-good', launch = false, mock = true, account } = {}) {
  const home = mkdtempSync(join(tmpdir(), 'pier-test-'));
  const dir = join(home, '.config', 'pier');
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, 'api-key'), bridgeKey, { mode: 0o600 });
  const events = join(home, 'events');
  writeFileSync(events, '');
  const env = {
    PATH: process.env.PATH, HOME: home, PROVIDER: provider, TEST_EVENTS: events,
    PIER_CHATGPT_AUTH: 'api-key', OPENAI_API_KEY: key, TELEAGENT_NODE: process.execPath, TELEAGENT_TOKEN: 't:a.b.c',
    TELEAGENT_DATA_DIR: join(home, 'no-app'), TELEAGENT_INSTALL_ID: 'test-install', WORKBUDDY_TOKEN: 'unit-test',
  };
  if (account) {
    delete env.PIER_CHATGPT_AUTH;
    env.PIER_CODEX_BIN = join(home, 'codex.mjs');
    writeFileSync(join(home, 'codex-mode'), account);
    if (account !== 'missing') writeFileSync(env.PIER_CODEX_BIN, readFileSync(join(root, 'tests/codex-fixture.mjs')), { mode: 0o700 });
  }
  const preload = mock ? ['--import', './tests/upstream-fixture.mjs'] : [];
  const child = launch
    ? spawn('/bin/sh', ['bin/launch.sh', provider, '0'], { env, cwd: root })
    : spawn(process.execPath, [...preload, 'server.mjs', '--api-key', bridgeKey, '--port', '0', '--min-interval-ms', '0'], { env, cwd: root });
  let log = '';
  child.stderr.on('data', d => { log += d; });
  child.stdout.on('data', d => { log += d; });
  t.after(async () => {
    if (child.exitCode == null && child.signalCode == null) {
      const exit = once(child, 'exit');
      child.kill();
      await exit;
    }
    rmSync(home, { recursive: true, force: true });
  });
  for (let n = 0; n < 100 && !log.includes('listening on') && child.exitCode == null; n++) await delay(25);
  const url = log.match(/http:\/\/127\.0\.0\.1:\d+/)?.[0];
  assert.ok(url, log);
  const get = path => fetch(url + path, { headers });
  const chat = (options = {}, signal) => fetch(url + '/v1/chat/completions', {
    method: 'POST', headers, body: JSON.stringify({ messages, ...options }), signal,
  });
  return {
    url, dir, get, chat, setMode: mode => writeFileSync(join(home, 'codex-mode'), mode), health: async () => (await get('/healthz')).json(),
    stats: async () => (await get('/admin/stats')).json(),
    events: () => readFileSync(events, 'utf8').split('\n').filter(Boolean).map(JSON.parse),
    log: () => log,
  };
}

test('real launch wrapper, no upstream key: local auth, health and recoverable errors without any network call', async t => {
  const b = await start(t, { key: '', mock: false, launch: true });
  assert.equal((await b.health()).provider, 'chatgpt');
  assert.equal((await b.health()).credential.configured, false);
  assert.equal((await b.health()).credential.verification, 'unconfigured');
  for (const path of ['/admin/stats', '/v1/models', '/v1/chat/completions']) {
    assert.equal((await fetch(b.url + path)).status, 401);
  }
  assert.equal((await b.get('/v1/models')).status, 503);
  assert.equal((await b.chat()).status, 503);
  assert.equal((await b.chat({ messages: [] })).status, 400);
  assert.equal((await b.chat({ stream: 'true' })).status, 400);
  assert.equal((await b.chat({ messages: [null] })).status, 400);
  const stats = await b.stats();
  assert.equal(stats.models, undefined);
  assert.match(stats.models_error, /OpenAI API Key/);
  assert.equal(stats.requests.pending, 0);
});

test('catalog deduplication, key rotation, file permissions, empty and invalid catalogs, recovery', async t => {
  const b = await start(t, { key: '' });
  const path = join(b.dir, 'openai-api-key');
  const set = name => writeFileSync(path, 'fixture-' + name, { mode: 0o600 });
  set('good');
  assert.equal((await b.health()).credential.ok, false);
  assert.equal((await b.health()).credential.verification, 'unverified');
  const [models, stats] = await Promise.all([b.get('/v1/models').then(r => r.json()), b.stats()]);
  assert.deepEqual(models.data, [{ id: 'project-a', object: 'model', created: 42, owned_by: 'openai' }]);
  assert.equal(stats.credential.ok, true);
  assert.equal(stats.credential.verification, 'verified');
  assert.equal(stats.default_model, 'gpt-5.4-mini');
  assert.deepEqual(b.events(), ['/v1/models']);
  set('other');
  assert.equal((await b.health()).credential.ok, false);
  assert.equal((await b.stats()).models[0].id, 'project-b');
  chmodSync(path, 0o644);
  assert.equal((await b.get('/v1/models')).status, 503);
  chmodSync(path, 0o600);
  set('bad');
  const denied = await b.get('/v1/models');
  assert.equal(denied.status, 401);
  assert.equal((await b.health()).credential.verification, 'failed');
  assert.doesNotMatch(await denied.text(), /fixture|private-upstream/);
  set('invalid');
  assert.equal((await b.get('/v1/models')).status, 502);
  set('empty');
  assert.deepEqual((await b.stats()).models, []);
  set('restricted');
  assert.equal((await b.get('/v1/models')).status, 403);
  assert.equal((await b.chat({ model: 'permitted' })).status, 200);
  set('good');
  assert.equal((await b.stats()).credential.ok, true);
  rmSync(path);
  assert.equal((await b.stats()).credential.ok, false);
});

test('a directory request in flight cannot return another account’s models after rotation', async t => {
  const b = await start(t, { key: '' });
  const file = join(b.dir, 'openai-api-key');
  writeFileSync(file, 'fixture-good', { mode: 0o600 });
  const pending = b.get('/v1/models');
  for (let i = 0; i < 100 && !b.events().length; i++) await delay(2);
  writeFileSync(file, 'fixture-other');
  assert.equal((await pending).status, 503);
  assert.equal((await b.stats()).models[0].id, 'project-b');
});

test('native JSON preserves options, tool calls and model IDs, sanitized errors and metadata only', async t => {
  const b = await start(t);
  const tools = [{ type: 'function', function: { name: 'weather' } }];
  const payload = { model: 'custom', max_tokens: 17, tools, tool_choice: 'auto', temperature: 0 };
  const completion = await (await b.chat(payload)).json();
  assert.equal(completion.model, 'custom');
  assert.equal(completion.choices[0].message.tool_calls[0].id, 'call_1');
  assert.equal(completion.usage.total_tokens, 13);
  assert.deepEqual(b.events()[1], { messages, model: 'custom', max_completion_tokens: 17, tools, tool_choice: 'auto', temperature: 0 });
  assert.equal((await (await b.chat()).json()).model, 'gpt-5.4-mini');
  for (const [model, code] of [['limited', 429], ['invalid', 502], ['offline', 502], ['timeout', 504], ['rejected', 401]]) {
    const r = await b.chat({ model });
    assert.equal(r.status, code);
    assert.doesNotMatch(await r.text(), /fixture|private-upstream|private-prompt/);
  }
  assert.equal((await b.health()).credential.ok, false);
  const stats = await b.stats();
  assert.deepEqual(stats.requests, { total: 7, errors: 5, pending: 0 });
  const history = join(b.dir, 'logs', 'requests-chatgpt.json');
  assert.equal(statSync(history).mode & 0o777, 0o600);
  assert.doesNotMatch(JSON.stringify(stats) + b.log() + readFileSync(history, 'utf8'), /fixture|private-|call_1/);
});

test('SSE keeps UTF-8 boundaries, holds queue through EOF, releases after error or abort', async t => {
  const b = await start(t);
  const slow = await b.chat({ stream: true, model: 'slow' });
  const controller = new AbortController();
  const cancelled = b.chat({ model: 'cancelled' }, controller.signal);
  await delay(30);
  controller.abort();
  await assert.rejects(cancelled, { name: 'AbortError' });
  const second = b.chat({ model: 'second' });
  const text = await slow.text();
  assert.match(text, /你好/);
  assert.match(text, /data: \[DONE\]/);
  assert.equal((await second).status, 200);
  assert.deepEqual(b.events().map(e => e.model ?? e), ['/v1/chat/completions', 'slow', 'end', '/v1/chat/completions', 'second']);
  for (const model of ['truncated', 'error-event']) {
    const stream = await (await b.chat({ model, stream: true })).text();
    assert.match(stream, /"error"/);
    assert.doesNotMatch(stream, /private-upstream|\[DONE\]/);
  }
  assert.equal((await b.chat()).status, 200);
  const stats = await b.stats();
  assert.equal(stats.requests.pending, 0);
  assert.equal(stats.recent.filter(e => e.status === 502).length, 2);
  assert.equal(stats.recent.filter(e => e.status === 499).length, 1);
});

for (const provider of ['teleagent', 'workbuddy']) {
  test(provider + ' still supports streaming and aggregated completions', async t => {
    const b = await start(t, { provider });
    const stats = await b.stats();
    assert.equal(stats.provider, provider);
    assert.equal(stats.default_model, provider === 'workbuddy' ? 'auto' : 'chat-pro');
    assert.equal((await (await b.chat()).json()).choices[0].message.content, '你好');
    assert.match(await (await b.chat({ stream: true })).text(), /你好/);
    assert.deepEqual((await b.stats()).requests, { total: 2, errors: 0, pending: 0 });
  });
}

test('rejects unknown providers and refuses to expose a paid upstream without local auth', () => {
  for (const provider of ['unknown', 'chatgpt']) {
    const child = spawnSync(process.execPath, ['server.mjs', '--provider', provider, '--port', '0'], {
      cwd: root, timeout: 3000, env: {}, encoding: 'utf8',
    });
    assert.equal(child.status, 1);
    assert.match(child.stderr, /未知 provider|BRIDGE_API_KEY/);
  }
});

test('default launch uses ChatGPT sign-in and the real catalog default, never the upstream API key', async t => {
  const b = await start(t, { launch: true, account: 'ok' });
  assert.equal((await b.health()).credential.verification, 'signed_in');
  assert.equal((await fetch(b.url + '/v1/models')).status, 401);
  assert.deepEqual((await (await b.get('/v1/models')).json()).data.map(m => m.id), ['first', 'test-default']);
  const reply = await (await b.chat()).json();
  assert.equal(reply.model, 'test-default');
  assert.equal(reply.usage.total_tokens, 10);
  assert.equal(reply.choices[0].message.content, '已收到');
  const sse = await (await b.chat({ stream: true, model: 'first', stream_options: { include_usage: true } })).text();
  assert.match(sse, /已收到/);
  assert.match(sse, /"total_tokens":10/);
  assert.match(sse, /data: \[DONE\]\n\n$/);
  assert.doesNotMatch(sse, /private/);
  const stats = await b.stats();
  assert.equal(stats.default_model, 'test-default');
  assert.equal(stats.recent[0].model, 'first');
  assert.doesNotMatch(JSON.stringify(stats) + b.log(), /private|@example|fixture-good/);
  assert.deepEqual(b.events(), [{ model: 'test-default' }, { model: 'first' }]);
});

test('account mode supports prerequisite recovery and never silently switches to API billing', async t => {
  const b = await start(t, { account: 'out' });
  for (const [mode, state] of [['out', 'login_required'], ['key', 'wrong_login']]) {
    b.setMode(mode);
    assert.equal((await b.health()).credential.verification, state);
    assert.equal((await b.chat()).status, 503);
  }
  b.setMode('empty');
  assert.equal((await b.stats()).default_model, '');
  assert.equal((await b.chat()).status, 503);
  b.setMode('bad');
  assert.doesNotMatch((await b.stats()).models_error, /private/);
  b.setMode('ok');
  assert.equal((await b.chat({ model: 'not-listed' })).status, 400);
  assert.equal((await b.chat({ tools: [{}] })).status, 400);
  assert.equal((await b.chat({ messages: [{ role: 'user', content: [{ type: 'image_url' }] }] })).status, 400);
  assert.equal(b.events().length, 0);
  assert.equal((await b.chat()).status, 200);
  b.setMode('out');
  assert.equal((await b.health()).credential.ok, false);
  const absent = await start(t, { account: 'missing' });
  assert.equal((await absent.health()).credential.verification, 'missing_cli');
});

test('account stream errors, premature exit and cancellation stay failures without recording conversation data', async t => {
  const b = await start(t, { account: 'failed' });
  assert.equal((await b.chat()).status, 429);
  const sse = await (await b.chat({ stream: true })).text();
  assert.match(sse, /rate_limit_error/);
  assert.doesNotMatch(sse, /private|\[DONE\]/);
  b.setMode('truncated');
  assert.equal((await b.chat()).status, 502);
  b.setMode('wait');
  const stop = new AbortController();
  const response = await b.chat({ stream: true }, stop.signal);
  assert.equal(response.status, 200);
  stop.abort();
  for (let n = 0; n < 30 && (await b.stats()).requests.pending; n++) await delay(50);
  const stats = await b.stats();
  assert.equal(stats.recent[0].status, 499);
  assert.equal(stats.requests.errors, 4);
  assert.doesNotMatch(JSON.stringify(stats) + b.log(), /private/);
});

test('ChatGPT account mode refuses non-local interfaces', () => {
  const result = spawnSync(process.execPath, ['server.mjs', '--provider', 'chatgpt', '--host', '0.0.0.0', '--api-key', bridgeKey], {
    cwd: root, env: {}, timeout: 3000, encoding: 'utf8',
  });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /只允许本机访问/);
});

test('account status and catalog in one stats response share a single signed-in client', async t => {
  const bridge = await start(t, { account: 'ok' });
  const stats = await bridge.stats();
  assert.equal(stats.credential.verification, 'signed_in');
  assert.equal(stats.models.length, 2);
  assert.equal(readFileSync(join(bridge.dir, '../..', 'account-reads'), 'utf8'), '1');
});
