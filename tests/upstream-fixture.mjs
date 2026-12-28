// Loaded only by test children with --import. No test can call an external host.
import { appendFileSync } from 'node:fs';
import { setTimeout as delay } from 'node:timers/promises';

const record = event => appendFileSync(process.env.TEST_EVENTS, JSON.stringify(event) + '\n');
const eventStream = (content, { slow, truncated, error } = {}) => {
  const bytes = new TextEncoder().encode('data: ' + JSON.stringify({
    choices: [{ index: 0, delta: { content }, finish_reason: 'stop' }],
  }) + '\n\n');
  const splitAt = bytes.indexOf(0xe4) + 1;
  let cancelled = false;
  return new Response(new ReadableStream({
    async start(controller) {
      controller.enqueue(bytes.slice(0, splitAt));
      await delay(5);
      if (cancelled) return;
      controller.enqueue(bytes.slice(splitAt));
      if (slow) await delay(250);
      if (cancelled) return;
      if (error) controller.enqueue(new TextEncoder().encode('data: {"error":{"message":"private-upstream"}}\n\n'));
      if (!truncated) controller.enqueue(new TextEncoder().encode('data: [DONE]\n\n'));
      record('end');
      controller.close();
    },
    cancel() { cancelled = true; record('cancel'); },
  }), { headers: { 'Content-Type': 'text/event-stream' } });
};

globalThis.fetch = async (url, init) => {
  const { origin, pathname } = new URL(url);
  if (process.env.PROVIDER === 'workbuddy') {
    if (pathname === '/v3/config') return Response.json({ data: { models: [{ id: 'auto', name: 'Auto' }] } });
    return eventStream('你好');
  }
  if (process.env.PROVIDER === 'teleagent') return eventStream('你好');
  if (origin !== 'https://api.openai.com' || init.redirect !== 'error') throw new Error('unexpected destination');
  const key = init.headers.Authorization;
  if (!/^Bearer fixture-/.test(key)) throw new Error('unexpected key');
  record(pathname);
  const error = (status, code) => Response.json({ error: { code, message: 'private-upstream ' + key } }, { status });
  if (key.endsWith('-bad')) return error(401, 'invalid_api_key');
  if (pathname === '/v1/models') {
    await delay(60);
    if (key.endsWith('-restricted')) return error(403, 'forbidden');
    if (key.endsWith('-empty')) return Response.json({ data: [] });
    if (key.endsWith('-invalid')) return Response.json({ invalid: true });
    return Response.json({ data: [{
      id: key.endsWith('-other') ? 'project-b' : 'project-a', created: 42, owned_by: 'openai',
    }] });
  }
  if (pathname !== '/v1/chat/completions' || init.method !== 'POST') throw new Error('unexpected route');
  const body = JSON.parse(init.body);
  record(body);
  if (body.model === 'limited') return error(429, 'insufficient_quota');
  if (body.model === 'rejected') return error(401, 'invalid_api_key');
  if (body.model === 'offline') throw new Error('private-upstream');
  if (body.model === 'timeout') throw new DOMException('private-upstream', 'TimeoutError');
  if (body.model === 'invalid') return new Response('not JSON');
  if (body.stream) return eventStream('你好', {
    slow: body.model === 'slow', truncated: body.model === 'truncated', error: body.model === 'error-event',
  });
  return Response.json({
    id: 'real-id-from-fixture', model: body.model, object: 'chat.completion',
    choices: [{ index: 0, message: { role: 'assistant', content: null, tool_calls: [{ id: 'call_1' }] }, finish_reason: 'tool_calls' }],
    usage: { total_tokens: 13 },
  });
};
