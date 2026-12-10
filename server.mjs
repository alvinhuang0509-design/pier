#!/usr/bin/env node
/**
 * cowbell — 把 TeleAgent（星辰超级智能体）的模型访问暴露为
 * 本地 OpenAI 兼容 API，供其他客户端共享同一个已登录账号。
 *
 * 复用 dsh-connect-teleagent 插件的 v1 签名实现（已对真实网关验证，
 * 2026-11-04 HTTP 200），凭据直接读取 ~/.dsh/.credentials.yaml，无需 DSH 运行。
 *
 * 端点：
 *   GET  /healthz           存活/凭据状态
 *   GET  /v1/models          OpenAI 格式模型列表（chat-nano/lite/pro）
 *   POST /v1/chat/completions OpenAI 格式对话（支持 stream:true SSE 与非流式）
 *   GET  /admin/stats        菜单栏面板用的运行统计（Bearer 鉴权，只读）
 *
 * 用法：
 *   node server.mjs [--port 8642] [--host 127.0.0.1] [--api-key SECRET]
 *                   [--default-model chat-pro] [--min-interval-ms 1500]
 *
 * 风控注意（重要）：
 *   网关风控是账号级的。本服务内置「串行 + 最小间隔」限流，默认一次只放行
 *   一个推理请求、请求间隔 ≥1.5s。请不要移除该限制，也不要绕过本服务直连
 *   网关并发探测；触发 40105 后应立即停用并等待，否则可能升级为 40109 封号。
 */

import { createServer } from 'node:http';
import { randomUUID } from 'node:crypto';
import { FALLBACK_MODELS, PROVIDER_ID, REQUEST_TIMEOUT_MS } from './lib/product.js';
import { buildInferHeaders, INFER_URL } from './lib/sign.js';
import { resolveCredential, tokenExpiresAtMs } from './lib/credential-store.mjs';

// ---------------------------------------------------------------- CLI args

function arg(name, fallback) {
  const i = process.argv.indexOf(`--${name}`);
  if (i === -1) return fallback;
  const v = process.argv[i + 1];
  return v && !v.startsWith('--') ? v : true;
}

const PORT = Number(arg('port', process.env.PORT || 8642));
const HOST = arg('host', '127.0.0.1');
const API_KEY = arg('api-key', process.env.BRIDGE_API_KEY || '');
const DEFAULT_MODEL = arg('default-model', 'chat-pro');
const MIN_INTERVAL_MS = Number(arg('min-interval-ms', 1500));

const KNOWN_MODELS = new Set(FALLBACK_MODELS.map((m) => m.id));

// ------------------------------------------------------ runtime stats
// 只驻留内存、只经 /admin/stats 读出（Bearer 鉴权）。不写盘，不记 prompt 内容。
const BOOT_AT = Date.now();
const stats = {
  total: 0,
  errors: 0,
  pending: 0,   // 排队中 + 在飞请求数，用于面板展示限流压力
  recent: [],   // 最近 20 条 { at, model, stream, status, ms, error? }
};

function recordRequest(entry) {
  stats.total += 1;
  if (entry.error) stats.errors += 1;
  stats.recent.unshift(entry);
  if (stats.recent.length > 20) stats.recent.length = 20;
}

// --------------------------------------------------- serialization queue
// 风控要求：绝不并发。同一时刻最多一个推理请求在飞，且请求之间保持间隔。
let chain = Promise.resolve();
let lastRequestAt = 0;

function enqueue(fn) {
  const run = chain.then(async () => {
    const wait = MIN_INTERVAL_MS - (Date.now() - lastRequestAt);
    if (wait > 0) await new Promise((r) => setTimeout(r, wait));
    try {
      return await fn();
    } finally {
      lastRequestAt = Date.now();
    }
  });
  // 失败不阻塞后续请求
  chain = run.catch(() => {});
  return run;
}

// ------------------------------------------------------------- upstream

function friendlyError(status, text) {
  const hints = [
    [/40105|疑似攻击/, '触发风控（疑似攻击）：请立即停止请求并降低频率，等待解封再继续。'],
    [/40109|current user is banned/, '账号已被风控封禁：停止所有请求，等待解封（通常 24h–7d）。'],
    [/40104|unsupported sign version/, '网关拒绝签名版本：请确认凭据 token 与 installId 匹配（重新登录可修复）。'],
    [/40103/, '时间戳不同步：检查本机系统时间。'],
    [/402|quota/i, '积分/额度不足。'],
  ];
  let hint = '';
  for (const [re, msg] of hints) if (re.test(text)) { hint = ` — ${msg}`; break; }
  return { status, body: { error: { message: `upstream HTTP ${status}${hint}`, type: 'upstream_error', upstream_body: text.slice(0, 500) } } };
}

// ---------------------------------------------------------------- helpers

function readBody(req, limit = 20 * 1024 * 1024) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on('data', (c) => {
      size += c.length;
      if (size > limit) { reject(new Error('payload too large')); req.destroy(); return; }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

function sendJson(res, status, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Content-Length': Buffer.byteLength(body) });
  res.end(body);
}

function unauthorized(res) {
  res.writeHead(401, { 'Content-Type': 'application/json; charset=utf-8', 'WWW-Authenticate': 'Bearer' });
  res.end(JSON.stringify({ error: { message: 'missing or invalid API key (Authorization: Bearer <key>)', type: 'invalid_api_key' } }));
}

function authorized(req) {
  if (!API_KEY) return true;
  const h = req.headers.authorization || '';
  const m = h.match(/^Bearer\s+(.+)$/i);
  return !!m && m[1].trim() === String(API_KEY);
}

// ------------------------------------------------------------------ SSE

/** 流式：上游 SSE 原样透传（已是 OpenAI 格式）。 */
async function streamPassthrough(upstream, res) {
  res.writeHead(200, {
    'Content-Type': 'text/event-stream; charset=utf-8',
    'Cache-Control': 'no-cache',
    Connection: 'keep-alive',
    'X-Accel-Buffering': 'no',
  });
  const reader = upstream.body.getReader();
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      res.write(value);
    }
  } finally {
    res.end();
  }
}

/** 非流式客户端：仍向上游请求 SSE（协议已验证的路径），再聚合为一个 JSON。 */
async function aggregateSse(upstream) {
  const text = await upstream.text();
  let content = '';
  let reasoning = '';
  let finishReason = null;
  let usage = null;
  let model = PROVIDER_ID;
  let role = 'assistant';
  let toolCalls; // parsed if present
  for (const line of text.split(/\r?\n/)) {
    if (!line.startsWith('data:')) continue;
    const data = line.slice(5).trim();
    if (!data || data === '[DONE]') continue;
    let evt;
    try { evt = JSON.parse(data); } catch { continue; }
    const choice = evt.choices?.[0];
    if (evt.model) model = evt.model;
    if (evt.usage) usage = evt.usage;
    if (!choice) continue;
    const delta = choice.delta ?? choice.message ?? {};
    if (typeof delta.content === 'string') content += delta.content;
    // 网关的思考过程放在非标准字段 `reasoning`（不是 reasoning_content）。
    if (typeof delta.reasoning === 'string') reasoning += delta.reasoning;
    if (typeof delta.reasoning_content === 'string') reasoning += delta.reasoning_content;
    if (Array.isArray(delta.tool_calls)) toolCalls = (toolCalls ?? []).concat(delta.tool_calls);
    if (typeof choice.finish_reason === 'string') finishReason = choice.finish_reason;
  }
  const message = { role, content };
  if (reasoning) message.reasoning_content = reasoning;
  if (toolCalls) message.tool_calls = toolCalls;
  return {
    id: `chatcmpl-${randomUUID()}`,
    object: 'chat.completion',
    created: Math.floor(Date.now() / 1000),
    model,
    choices: [{ index: 0, message, finish_reason: finishReason ?? 'stop' }],
    ...(usage ? { usage } : {}),
  };
}

// ---------------------------------------------------- chat/completions

async function handleChat(req, res, rawBody) {
  let parsed;
  try { parsed = JSON.parse(rawBody || '{}'); } catch { return sendJson(res, 400, { error: { message: 'invalid JSON body', type: 'invalid_request_error' } }); }

  const { credential } = await resolveCredential();

  const model = KNOWN_MODELS.has(parsed.model) ? parsed.model : DEFAULT_MODEL;
  const wantStream = parsed.stream === true;

  // 组装上游 body：只透传网关认识的字段。
  const messages = (parsed.messages ?? []).map((m) => ({
    role: m.role, content: typeof m.content === 'string' ? m.content : m.content,
  }));
  const body = { model, messages, stream: true };
  if (Array.isArray(parsed.tools) && parsed.tools.length) body.tools = parsed.tools;
  if (typeof parsed.max_tokens === 'number') body.max_tokens = parsed.max_tokens;
  if (typeof parsed.temperature === 'number') body.temperature = parsed.temperature;

  // ⚠️ 只序列化一次：这串字节同时参与签名与传输。
  const bodyStr = JSON.stringify(body);
  const headers = buildInferHeaders({ credential, body: bodyStr, method: 'POST' });

  const startedAt = Date.now();
  stats.pending += 1;
  const finish = (extra) => {
    stats.pending = Math.max(0, stats.pending - 1);
    recordRequest({ at: startedAt, model, stream: wantStream, ms: Date.now() - startedAt, ...extra });
  };

  const result = await enqueue(async () => {
    const resp = await fetch(INFER_URL, {
      method: 'POST',
      headers,
      body: bodyStr,
      signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
    });
    if (!resp.ok) {
      const text = await resp.text().catch(() => '');
      const err = friendlyError(resp.status, text);
      const e = new Error('upstream');
      e.reply = err;
      throw e;
    }
    return resp;
  }).catch((e) => e);

  if (result instanceof Error && result.reply) {
    finish({ status: result.reply.status, error: result.reply.body?.error?.message || 'upstream error' });
    return sendJson(res, result.reply.status, result.reply.body);
  }
  if (result instanceof Error) {
    finish({ status: 502, error: result.message });
    return sendJson(res, 502, { error: { message: `upstream fetch failed: ${result.message}`, type: 'server_error' } });
  }

  finish({ status: 200 });
  if (wantStream) return streamPassthrough(result, res);
  const completion = await aggregateSse(result);
  return sendJson(res, 200, completion);
}

// ---------------------------------------------------------------- server

const server = createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const path = url.pathname.replace(/\/+$/, '') || '/';

  try {
    if (path === '/healthz') {
      let cred = {};
      try {
        const { credential, expiresAtMs } = await resolveCredential();
        cred = { source: credential.source, expires_at: expiresAtMs, ok: !expiresAtMs || expiresAtMs > Date.now() };
      } catch (e) { cred = { ok: false, error: e.message }; }
      return sendJson(res, 200, { status: 'ok', provider: PROVIDER_ID, api: 'openai-compatible', credential: cred });
    }

    if (!authorized(req)) return unauthorized(res);

    if (req.method === 'GET' && path === '/v1/models') {
      return sendJson(res, 200, {
        object: 'list',
        data: FALLBACK_MODELS.map((m) => ({
          id: m.id, object: 'model', created: 1730000000, owned_by: PROVIDER_ID,
          ...(m.name ? { display_name: m.name } : {}),
        })),
      });
    }

    if (req.method === 'GET' && path === '/admin/stats') {
      let cred = {};
      try {
        const { credential, expiresAtMs } = await resolveCredential();
        cred = { source: credential.source, expires_at: expiresAtMs, ok: !expiresAtMs || expiresAtMs > Date.now() };
      } catch (e) { cred = { ok: false, error: e.message }; }
      return sendJson(res, 200, {
        status: 'ok',
        provider: PROVIDER_ID,
        started_at: BOOT_AT,
        uptime_ms: Date.now() - BOOT_AT,
        requests: { total: stats.total, errors: stats.errors, pending: stats.pending },
        recent: stats.recent,
        rate: { concurrency: 1, min_interval_ms: MIN_INTERVAL_MS },
        default_model: DEFAULT_MODEL,
        api_key: API_KEY ? 'required' : 'disabled',
        credential: cred,
      });
    }

    if (req.method === 'POST' && path === '/v1/chat/completions') {
      const raw = await readBody(req);
      return await handleChat(req, res, raw);
    }

    return sendJson(res, 404, { error: { message: `not found: ${req.method} ${path}`, type: 'invalid_request_error' } });
  } catch (error) {
    return sendJson(res, 500, { error: { message: error.message || String(error), type: 'server_error' } });
  }
});

server.listen(PORT, HOST, () => {
  console.log(`[cowbell] listening on http://${HOST}:${PORT}/v1`);
  console.log(`  models endpoint : GET  /v1/models`);
  console.log(`  chat endpoint   : POST /v1/chat/completions`);
  console.log(`  admin stats     : GET  /admin/stats (Bearer)`);
  console.log(`  api key         : ${API_KEY ? 'required (Bearer)' : 'disabled (open on this interface)'}`);
  console.log(`  rate control    : serial + >=${MIN_INTERVAL_MS}ms interval (账号风控保护，勿移除)`);
  if (HOST !== '127.0.0.1' && HOST !== 'localhost') {
    console.log(`  ⚠️ 监听在非回环地址：其他设备可访问。务必设置 --api-key。`);
  }
});
