#!/usr/bin/env node
/**
 * Pier — 每个进程桥接一个上游，暴露统一的本地 OpenAI 兼容接口。
 * --provider teleagent | workbuddy | chatgpt
 *
 * 端点：
 *   GET  /healthz           存活/凭据状态
 *   GET  /v1/models          当前上游的模型目录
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
import { once } from 'node:events';
import { readFileSync, writeFileSync, renameSync, mkdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { FALLBACK_MODELS as TELEAGENT_MODELS, PROVIDER_ID as TELEAGENT_ID, REQUEST_TIMEOUT_MS as TELEAGENT_TIMEOUT } from './lib/product.js';
import { buildInferHeaders, INFER_URL } from './lib/sign.js';
import { resolveCredential } from './lib/credential-store.mjs';
import {
  chatStream as workbuddyChatStream,
  prepareWorkBuddyBody,
  resolveWorkBuddyCredential,
  fetchWorkBuddyModels,
  fallbackModelsOf as workbuddyModels,
  FALLBACK_MODELS_LIVE as WORKBUDDY_FALLBACK,
  REQUEST_TIMEOUT_MS as WORKBUDDY_TIMEOUT,
} from './lib/workbuddy-wire.mjs';

import {
  DEFAULT_MODEL as CHATGPT_DEFAULT, credentialHealth, fetchChatGPTModels,
  chatGPTCompletion, transportError, OpenAIError,
} from './lib/chatgpt-wire.mjs';
import { codexHealth, codexCatalog, codexCompletion, selectModel } from './lib/codex-wire.mjs';

// ---------------------------------------------------------------- CLI args

function arg(name, fallback) {
  const i = process.argv.indexOf(`--${name}`);
  if (i === -1) return fallback;
  const v = process.argv[i + 1];
  return v && !v.startsWith('--') ? v : true;
}

const PROVIDER = String(arg('provider', process.env.PROVIDER || TELEAGENT_ID)).trim().toLowerCase();
const CHATGPT_AUTH = arg('chatgpt-auth', process.env.PIER_CHATGPT_AUTH || 'account');
const ACCOUNT_MODE = PROVIDER === 'chatgpt' && CHATGPT_AUTH === 'account';
const PROVIDERS = new Map([
  [TELEAGENT_ID, { port: 8642, defaultModel: 'chat-pro', timeoutMs: TELEAGENT_TIMEOUT }],
  ['workbuddy', { port: 8643, defaultModel: 'auto', timeoutMs: WORKBUDDY_TIMEOUT }],
  ['chatgpt', { port: 8644, defaultModel: ACCOUNT_MODE ? 'auto' : CHATGPT_DEFAULT, timeoutMs: ACCOUNT_MODE ? 240_000 : 120_000 }],
]);
const ACTIVE_PROVIDER = PROVIDERS.get(PROVIDER);
if (!ACTIVE_PROVIDER) throw new Error('未知 provider，请选择 teleagent、workbuddy 或 chatgpt');
const IS_CHATGPT = PROVIDER === 'chatgpt';
const PORT = Number(arg('port', process.env.PORT || ACTIVE_PROVIDER.port));
const HOST = arg('host', '127.0.0.1');
const API_KEY = arg('api-key', process.env.BRIDGE_API_KEY || '');
const DEFAULT_MODEL = arg('default-model', process.env.DEFAULT_MODEL || ACTIVE_PROVIDER.defaultModel);
const MIN_INTERVAL_MS = Number(arg('min-interval-ms', 1500));
if (typeof API_KEY !== 'string' || (IS_CHATGPT && !API_KEY.trim())) {
  throw new Error('请设置独立的本机访问密钥 BRIDGE_API_KEY 或 --api-key');
}
if (IS_CHATGPT && !['account', 'api-key'].includes(CHATGPT_AUTH)) throw new Error('未知 ChatGPT 登录方式');
if (ACCOUNT_MODE && !['127.0.0.1', '::1', 'localhost'].includes(HOST)) throw new Error('ChatGPT 账号模式只允许本机访问');
if (IS_CHATGPT && API_KEY === process.env.OPENAI_API_KEY?.trim()) {
  throw new Error('本机访问密钥和 OpenAI API Key 必须分别设置');
}
if (typeof DEFAULT_MODEL !== 'string' || !DEFAULT_MODEL.trim()) throw new Error('请指定默认模型 ID');
if (!Number.isFinite(MIN_INTERVAL_MS) || MIN_INTERVAL_MS < 0) throw new Error('最小间隔必须为非负数');

const KNOWN_MODELS = new Set(TELEAGENT_MODELS.map((m) => m.id));

// ------------------------------------------------------------- providers
// TeleAgent 和 WorkBuddy 沿用各自的协议，ChatGPT 默认使用 Codex 的账号授权。

/** 解析当前 provider 的凭据与到期时间。 */
async function activeCredential() {
  if (PROVIDER === 'workbuddy') {
    const cred = await resolveWorkBuddyCredential();
    return {
      credential: cred,
      wireCredential: cred,
      expiresAtMs: cred.expiresAtMs || 0,
      source: cred.source,
    };
  }
  const { credential, expiresAtMs } = await resolveCredential();
  return {
    credential,
    wireCredential: credential,
    expiresAtMs: expiresAtMs || 0,
    source: credential.source || 'unknown',
  };
}

// 模型目录缓存：WorkBuddy 要从 /v3/config 现拉（约 60 个），不能每个请求都打一次。
// /v1/models 与 /admin/stats 共用同一份，10 分钟内不重复拉取。
const MODELS_TTL_MS = 10 * 60 * 1000;
let modelsCache = { at: 0, provider: null, list: [] };

/** 当前 provider 的模型目录（带缓存）。失败时回退到内置列表。 */
async function currentModels() {
  if (IS_CHATGPT) return ACCOUNT_MODE ? (await codexCatalog()).models : fetchChatGPTModels();
  if (modelsCache.provider === PROVIDER && Date.now() - modelsCache.at < MODELS_TTL_MS
      && modelsCache.list.length > 0) {
    return modelsCache.list;
  }
  let list;
  let source = 'built_in';
  if (PROVIDER === 'workbuddy') {
    try {
      const cred = await resolveWorkBuddyCredential();
      list = await fetchWorkBuddyModels(cred);
      source = list === WORKBUDDY_FALLBACK ? 'fallback' : 'upstream';
    } catch {
      source = 'fallback';
      list = workbuddyModels({ domain: process.env.WORKBUDDY_DOMAIN || 'www.workbuddy.cn' });
    }
  } else {
    list = TELEAGENT_MODELS;
  }
  modelsCache = { at: Date.now(), provider: PROVIDER, list, source };
  return list;
}

/** 凭据健康对象（供 /healthz 与 /admin/stats 复用）。 */
async function healthCredential() {
  if (IS_CHATGPT) return { cred: ACCOUNT_MODE ? await codexHealth() : credentialHealth() };
  try {
    const { credential, expiresAtMs, source } = await activeCredential();
    return {
      cred: { source, expires_at: expiresAtMs || undefined, ok: !expiresAtMs || expiresAtMs > Date.now() },
      expiresAtMs,
    };
  } catch (e) {
    return { cred: { ok: false, error: e.message }, expiresAtMs: 0 };
  }
}

/** 构造发给上游的请求：不同 provider 的 body / headers / URL 完全不同。 */
async function buildUpstreamRequest(parsed, credential) {
  if (PROVIDER === 'workbuddy') {
    const bodyStr = prepareWorkBuddyBody(JSON.stringify({
      model: parsed.model,
      messages: parsed.messages,
      ...(parsed.tools ? { tools: parsed.tools } : {}),
      ...(parsed.max_tokens ? { max_tokens: parsed.max_tokens } : {}),
      ...(parsed.temperature !== undefined ? { temperature: parsed.temperature } : {}),
    }));
    return { bodyStr, headers: undefined, url: undefined, mode: 'workbuddy' };
  }
  const model = KNOWN_MODELS.has(parsed.model) ? parsed.model : DEFAULT_MODEL;
  const messages = (parsed.messages ?? []).map(({ role, content }) => ({ role, content }));
  const body = { model, messages, stream: true };
  if (Array.isArray(parsed.tools) && parsed.tools.length) body.tools = parsed.tools;
  if (typeof parsed.max_tokens === 'number') body.max_tokens = parsed.max_tokens;
  if (typeof parsed.temperature === 'number') body.temperature = parsed.temperature;
  const bodyStr = JSON.stringify(body);
  return {
    bodyStr,
    headers: buildInferHeaders({ credential, body: bodyStr, method: 'POST' }),
    url: INFER_URL,
    mode: 'teleagent',
  };
}

// ------------------------------------------------------ runtime stats
// 只经 /admin/stats 读出（Bearer 鉴权）。最近 20 条请求含请求/返回摘要，
// 持久化到 ~/.config/pier/logs/requests-<provider>.json（0600，仅本机），重启服务不丢。
const BOOT_AT = Date.now();
const stats = {
  total: 0,
  errors: 0,
  pending: 0,   // 排队中 + 在飞请求数，用于面板展示限流压力
  recent: [],   // 最近 20 条 { at, model, stream, status, ms, error? }
};


// 请求历史持久化：重启服务后「请求」页仍能看到最近的调用记录。
// 存在 ~/.config/pier/logs/requests-<provider>.json（0600，只在本机），
// 只保留最近 20 条（含请求/返回摘要），不落盘任何上游鉴权信息。
const HISTORY_DIR = join(homedir(), '.config', 'pier', 'logs');
const HISTORY_FILE = join(HISTORY_DIR, `requests-${PROVIDER}.json`);
const HISTORY_LIMIT = 20;

function loadHistory() {
  try {
    const data = JSON.parse(readFileSync(HISTORY_FILE, 'utf8'));
    if (!data || typeof data !== 'object') return;
    if (Number.isFinite(data.total)) stats.total = Number(data.total);
    if (Number.isFinite(data.errors)) stats.errors = Number(data.errors);
    if (Array.isArray(data.recent)) {
      stats.recent = data.recent.filter((e) => e && typeof e === 'object').slice(0, HISTORY_LIMIT);
    }
  } catch { /* 第一次运行或文件损坏：从空历史开始 */ }
}

function saveHistory() {
  try {
    mkdirSync(HISTORY_DIR, { recursive: true, mode: 0o700 });
    const tmp = `${HISTORY_FILE}.tmp`;
    writeFileSync(tmp, JSON.stringify({
      provider: PROVIDER,
      saved_at: Date.now(),
      total: stats.total,
      errors: stats.errors,
      recent: stats.recent,
    }), { mode: 0o600 });
    renameSync(tmp, HISTORY_FILE);
  } catch (e) {
    console.error('[pier] 保存请求历史失败:', e.message);
  }
}

function recordRequest(entry) {
  stats.total += 1;
  if (entry.error) stats.errors += 1;
  stats.recent.unshift(entry);
  if (stats.recent.length > HISTORY_LIMIT) stats.recent.length = HISTORY_LIMIT;
  saveHistory();
}

loadHistory();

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
      if (size > limit) {
        chunks.length = 0;
        reject(Object.assign(new Error('payload too large'), { status: 413 }));
        return;
      }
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

/**
 * 流式：上游 SSE 原样透传（已是 OpenAI 格式）。
 * 顺便把 SSE 文本攒起来，请求结束后解析出聚合后的回复正文，
 * 旧版适配器仍记录摘要，ChatGPT 只记录运行元数据。
 */
async function streamPassthrough(upstream, res, signal) {
  res.writeHead(200, {
    'Content-Type': 'text/event-stream; charset=utf-8',
    'Cache-Control': 'no-store',
    Connection: 'keep-alive',
    'X-Accel-Buffering': 'no',
  });
  const decoder = new TextDecoder();
  let raw = '';
  let ended = false;
  for await (const chunk of upstream.body) {
    signal.throwIfAborted();
    if (!IS_CHATGPT) {
      if (!res.write(chunk)) await once(res, 'drain', { signal });
      if (raw.length < 256 * 1024) raw += decoder.decode(chunk, { stream: true });
      continue;
    }
    // 按行保留事件边界和跨块 UTF-8，不将上游错误原文或不完整的流当成成功。
    raw += decoder.decode(chunk, { stream: true });
    const lines = raw.split('\n');
    raw = lines.pop();
    for (const line of lines) {
      if (line.startsWith('data:')) {
        const data = line.slice(5).trim();
        if (data === '[DONE]') ended = true;
        else if (data && JSON.parse(data)?.error) throw transportError();
      }
      if (!res.write(line + '\n')) await once(res, 'drain', { signal });
    }
  }
  if (IS_CHATGPT && !ended) throw transportError();
  res.end();
  return raw + decoder.decode();
}

/** 把上游 SSE 文本解析成 { content, reasoning, usage }（供记录） */
function summarizeSse(text) {
  let content = '';
  let reasoning = '';
  let usage = null;
  for (const line of String(text || '').split(/\r?\n/)) {
    if (!line.startsWith('data:')) continue;
    const data = line.slice(5).trim();
    if (!data || data === '[DONE]') continue;
    let evt;
    try { evt = JSON.parse(data); } catch { continue; }
    if (evt.usage) usage = evt.usage;
    const choice = evt.choices?.[0];
    if (!choice) continue;
    const delta = choice.delta ?? choice.message ?? {};
    if (typeof delta.content === 'string') content += delta.content;
    if (typeof delta.reasoning === 'string') reasoning += delta.reasoning;
    if (typeof delta.reasoning_content === 'string') reasoning += delta.reasoning_content;
  }
  return { content, reasoning, usage };
}

/** 非流式客户端：仍向上游请求 SSE（协议已验证的路径），再聚合为一个 JSON。 */
async function aggregateSse(upstream) {
  const text = await upstream.text();
  let content = '';
  let reasoning = '';
  let finishReason = null;
  let usage = null;
  let model = PROVIDER;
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

  if (!Array.isArray(parsed?.messages) || !parsed.messages.length ||
      parsed.messages.some(m => !m || typeof m.role !== 'string' || !m.role) ||
      (parsed.stream !== undefined && typeof parsed.stream !== 'boolean') ||
      (parsed.model !== undefined && (typeof parsed.model !== 'string' || !parsed.model.trim()))) {
    return sendJson(res, 400, { error: { message: '请提供非空 messages、有效的角色、模型 ID 和布尔值 stream。', type: 'invalid_request_error' } });
  }

  if (IS_CHATGPT && parsed.model && (parsed.model.length > 256 || /\s/.test(parsed.model))) {
    return sendJson(res, 400, { error: { message: '模型 ID 格式异常。', type: 'invalid_request_error' } });
  }
  // ChatGPT 由各自的适配器检查模型，不擅自替换用户明确选择的 ID。
  let model = parsed.model ?? DEFAULT_MODEL;
  if (!IS_CHATGPT) {
    const models = await currentModels();
    if (!models.some(m => m.id === model)) {
      model = models.some(m => m.id === DEFAULT_MODEL) ? DEFAULT_MODEL : models[0]?.id;
    }
  }
  const wantStream = parsed.stream === true;
  const startedAt = Date.now();
  const entry = { at: startedAt, provider: PROVIDER, model, stream: wantStream };
  if (!IS_CHATGPT) {
    entry.request = {
      model, stream: wantStream,
      messages: parsed.messages.map(m => ({
        role: m.role, content: typeof m.content === 'string' ? m.content.slice(0, 8000) : '[non-text]',
      })),
      ...(Number.isInteger(parsed.max_tokens) ? { max_tokens: parsed.max_tokens } : {}),
      ...(typeof parsed.temperature === 'number' ? { temperature: parsed.temperature } : {}),
    };
  }

  if (res.destroyed) return;
  const client = new AbortController();
  res.once('close', () => { if (!res.writableFinished) client.abort(); });
  stats.pending += 1;
  try {
    // 直到正文读完才释放队列。排队期间取消的请求不能再产生上游费用。
    await enqueue(async () => {
      client.signal.throwIfAborted();
      const signal = AbortSignal.any([client.signal, AbortSignal.timeout(ACTIVE_PROVIDER.timeoutMs)]);
      const input = { ...parsed, model };
      if (IS_CHATGPT) {
        const adapter = ACCOUNT_MODE ? codexCompletion : chatGPTCompletion;
        const { completion, response, markVerified, model: selected } = await adapter(input, signal);
        if (selected) entry.model = selected;
        if (wantStream) {
          await streamPassthrough(response, res, signal);
          markVerified?.();
        } else {
          sendJson(res, 200, completion);
        }
        return;
      }

      const { wireCredential } = await activeCredential();
      const upstream = await buildUpstreamRequest(input, wireCredential);
      const resp = upstream.mode === 'workbuddy'
        ? await workbuddyChatStream(wireCredential, upstream.bodyStr, signal)
        : await fetch(upstream.url, { method: 'POST', headers: upstream.headers, body: upstream.bodyStr, signal });
      if (!resp.ok) {
        const text = await resp.text().catch(() => '');
        throw Object.assign(new Error('upstream'), { reply: friendlyError(resp.status, text) });
      }
      const completion = wantStream ? null : await aggregateSse(resp);
      const summary = wantStream ? summarizeSse(await streamPassthrough(resp, res, signal)) : {
        content: completion.choices[0].message.content,
        reasoning: completion.choices[0].message.reasoning_content,
        usage: completion.usage,
      };
      entry.response = {
        content: summary.content.slice(0, 8000),
        ...(summary.reasoning ? { reasoning: summary.reasoning.slice(0, 8000) } : {}),
        ...(summary.usage ? { usage: summary.usage } : {}),
      };
      if (completion) sendJson(res, 200, completion);
    });
    entry.status = 200;
  } catch (error) {
    const { status, body } = IS_CHATGPT ? transportError(error).reply : error.reply ?? {
      status: 502, body: { error: { message: '上游请求失败，请检查网络和凭据后重试。', type: 'server_error' } },
    };
    entry.status = client.signal.aborted ? 499 : status;
    entry.error = client.signal.aborted ? '客户端已断开' : body.error.message;
    if (res.destroyed || res.writableEnded) return;
    if (res.headersSent) res.end('data: ' + JSON.stringify(body) + '\n\n');
    else sendJson(res, status, body);
  } finally {
    stats.pending -= 1;
    recordRequest({ ...entry, ms: Date.now() - startedAt });
  }
}

// ---------------------------------------------------------------- server

const server = createServer(async (req, res) => {
  try {
    res.setHeader('Cache-Control', 'no-store');
    const path = new URL(req.url, 'http://localhost').pathname.replace(/\/+$/, '') || '/';
    if (path === '/healthz') {
      const { cred } = await healthCredential();
      return sendJson(res, 200, { status: 'ok', provider: PROVIDER, api: 'openai-compatible', credential: cred });
    }

    if (!authorized(req)) return unauthorized(res);

    if (req.method === 'GET' && path === '/v1/models') {
      const models = await currentModels();
      return sendJson(res, 200, {
        object: 'list',
        data: IS_CHATGPT && !ACCOUNT_MODE ? models : models.map((m) => ({
          id: m.id, object: 'model', owned_by: PROVIDER,
          ...(m.name ? { display_name: m.name } : {}),
        })),
      });
    }

    if (req.method === 'GET' && path === '/admin/stats') {
      let models, modelsError, cred;
      try {
        // 目录与账号来自同一次 Codex 查询，避免第二个进程超时或恰好切换账号造成矛盾。
        if (ACCOUNT_MODE) ({ models, credential: cred } = await codexCatalog());
        else models = await currentModels();
      } catch (error) {
        if (!IS_CHATGPT) throw error;
        modelsError = transportError(error).message;
      }
      if (!cred) ({ cred } = await healthCredential());
      const defaultModel = ACCOUNT_MODE ? selectModel(models, DEFAULT_MODEL) || ''
        : IS_CHATGPT || models.some(m => m.id === DEFAULT_MODEL) ? DEFAULT_MODEL : models[0]?.id || DEFAULT_MODEL;
      return sendJson(res, 200, {
        status: 'ok',
        provider: PROVIDER,
        started_at: BOOT_AT,
        uptime_ms: Date.now() - BOOT_AT,
        requests: { total: stats.total, errors: stats.errors, pending: stats.pending },
        recent: stats.recent,
        rate: { concurrency: 1, min_interval_ms: MIN_INTERVAL_MS },
        default_model: defaultModel,
        api_key: API_KEY ? 'required' : 'disabled',
        credential: cred,
        models: models?.map((m) => ({ id: m.id, display_name: m.name })),
        models_error: modelsError,
        models_source: IS_CHATGPT ? (models ? 'upstream' : undefined) : modelsCache.source,
      });
    }

    if (req.method === 'POST' && path === '/v1/chat/completions') {
      const raw = await readBody(req);
      return await handleChat(req, res, raw);
    }

    return sendJson(res, 404, { error: { message: `not found: ${req.method} ${path}`, type: 'invalid_request_error' } });
  } catch (error) {
    if (res.headersSent || res.destroyed) return res.end();
    if (error.status === 413) return sendJson(res, 413, { error: { message: error.message, type: 'invalid_request_error' } });
    if (error instanceof OpenAIError) return sendJson(res, error.reply.status, error.reply.body);
    return sendJson(res, 500, { error: { message: '本地请求处理失败，请检查服务配置。', type: 'server_error' } });
  }
});

// launchd 停止服务时同步结束它启动的官方客户端，避免对话继续占用额度。
if (ACCOUNT_MODE) {
  for (const signal of ['SIGINT', 'SIGTERM']) process.once(signal, () => process.exit(0));
}
server.listen(PORT, HOST, () => {
  console.log(`[pier] listening on http://${HOST}:${server.address().port}/v1`);
  console.log(`  models endpoint : GET  /v1/models`);
  console.log(`  chat endpoint   : POST /v1/chat/completions`);
  console.log(`  admin stats     : GET  /admin/stats (Bearer)`);
  console.log(`  provider        : ${PROVIDER}`);
  console.log(`  api key         : ${API_KEY ? 'required (Bearer)' : 'disabled (open on this interface)'}`);
  console.log(`  rate control    : serial + >=${MIN_INTERVAL_MS}ms interval (账号风控保护，勿移除)`);
  if (HOST !== '127.0.0.1' && HOST !== 'localhost') {
    console.log(`  ⚠️ 监听在非回环地址：其他设备可访问。务必设置 --api-key。`);
  }
});
