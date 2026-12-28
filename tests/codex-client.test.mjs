import { test } from 'node:test';
import assert from 'node:assert/strict';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { resolveCodexClient } from '../lib/codex-wire.mjs';

const bundled = '/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex';
const nested = '/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex';
const managed = join(homedir(), '.config/pier/tools/node_modules/.bin/codex');
const brew = '/opt/homebrew/bin/codex';
const choose = (files, override = '') => resolveCodexClient(file => files.includes(file), override);

test('prefer the ChatGPT client to older managed and Homebrew installations', () => {
  assert.equal(choose([brew, managed, nested, bundled]), bundled);
  assert.equal(choose([managed, brew, nested]), nested);
  const personal = join(homedir(), bundled);
  assert.equal(choose([managed, personal, brew]), personal);
});

test('keep the independent CLI fallback if ChatGPT is absent', () => {
  assert.equal(choose([brew, managed]), managed);
  assert.equal(choose([brew]), brew);
  assert.equal(choose([]), undefined);
});

test('an explicitly selected client never falls back to another login', () => {
  assert.equal(choose([bundled, brew], brew), brew);
  assert.equal(choose([bundled], brew), undefined);
});
