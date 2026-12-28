#!/usr/bin/env node
import { createInterface } from 'node:readline';
import { readFileSync, appendFileSync } from 'node:fs';
import { join } from 'node:path';
import assert from 'node:assert/strict';

const home = process.env.HOME;
const mode = readFileSync(join(home, 'codex-mode'), 'utf8');
const args = process.argv.slice(2);
const send = value => process.stdout.write(JSON.stringify(value) + '\n');
assert.equal(process.env.BRIDGE_API_KEY, undefined);
assert.equal(process.env.OPENAI_API_KEY, undefined);
assert.equal(process.env.CODEX_API_KEY, undefined);
assert.ok(!args.join(' ').includes('private-prompt'));
if (args[0] === 'app-server') {
  for await (const line of createInterface({ input: process.stdin })) {
    const { id, method, params } = JSON.parse(line);
    if (method === 'initialize') send({ id, result: {} });
    if (method === 'account/read') {
      assert.equal(params.refreshToken, false);
      appendFileSync(join(home, 'account-reads'), '1');
      send({ id, result: { account: mode === 'out' ? null : {
        type: mode === 'key' ? 'apiKey' : 'chatgpt', email: 'private@example.org',
      } } });
    }
    if (method === 'model/list') {
      if (mode === 'bad') send({ id, error: { message: 'private-failure' } });
      else if (mode === 'empty') send({ id, result: { data: [] } });
      else if (params.cursor === 'more') send({ id, result: { data: [
        { model: 'test-default', displayName: 'Profile model', isDefault: true },
      ] } });
      else send({ id, result: { data: [{ model: 'first' }, { model: 'private-hidden', hidden: true }], nextCursor: 'more' } });
    }
  }
} else {
  assert.equal(args[0], 'exec');
  for (const field of ['--ephemeral', '--ignore-user-config', 'read-only', 'features.shell_tool=false', 'features.apps=false']) {
    assert.ok(args.includes(field));
  }
  let prompt = '';
  for await (const chunk of process.stdin) prompt += chunk;
  assert.ok(prompt.includes('private-prompt'));
  appendFileSync(join(home, 'events'), JSON.stringify({ model: args[args.indexOf('--model') + 1] }) + '\n');
  send({ type: 'turn.started' });
  if (mode === 'wait') await new Promise(resolve => setTimeout(resolve, 15000));
  if (mode === 'failed') send({ type: 'turn.failed', error: { message: 'private-failure 429' } });
  else {
    send({ type: 'item.completed', item: { type: 'reasoning', text: 'private-reasoning' } });
    send({ type: 'item.completed', item: { type: 'agent_message', text: '已收到' } });
    if (mode !== 'truncated') send({ type: 'turn.completed', usage: { input_tokens: 7, output_tokens: 3 } });
  }
}
