import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, existsSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

test('install and remove the ChatGPT service without TeleAgent or changes to real launchd jobs', {
  skip: process.platform !== 'darwin',
}, t => {
  const home = mkdtempSync(join(tmpdir(), 'pier-install-'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const commands = join(home, 'commands');
  mkdirSync(commands);
  // Never change launchd jobs or call running services on the developer's Mac.
  writeFileSync(join(commands, 'launchctl'), '#!/bin/sh\necho "$@" >> "$HOME/actions"\nexit 1\n', { mode: 0o700 });
  writeFileSync(join(commands, 'curl'), '#!/bin/sh\nexit 1\n', { mode: 0o700 });
  const run = flag => execFileSync('/bin/sh', ['bin/install-daemon.sh', flag], {
    cwd: join(import.meta.dirname, '..'), encoding: 'utf8',
    env: { HOME: home, PATH: commands + ':' + process.env.PATH, PIER_TEST_SKIP_LOG_MIGRATION: '1' },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  const plist = join(home, 'Library/LaunchAgents/com.hu.pier.chatgpt.plist');
  run('--no-menubar');
  const text = readFileSync(plist, 'utf8');
  assert.match(text, /<string>chatgpt<\/string>/);
  assert.match(text, /<string>8644<\/string>/);
  assert.match(text, /<key>RunAtLoad<\/key><false\/>/);
  assert.doesNotMatch(text, /API_KEY|api-key/);
  assert.ok(existsSync(join(home, 'Library/Application Support/pier/lib/chatgpt-wire.mjs')));
  assert.ok(existsSync(join(home, 'Library/Application Support/pier/lib/codex-wire.mjs')));
  execFileSync('/usr/bin/plutil', ['-lint', plist]);
  assert.doesNotMatch(readFileSync(join(home, 'actions'), 'utf8'), /kickstart|bootstrap/);
  assert.match(run('--status'), /chatgpt :8644/);
  run('--remove');
  assert.equal(existsSync(plist), false);
  assert.ok(existsSync(join(home, '.config/pier/api-key')));
});
