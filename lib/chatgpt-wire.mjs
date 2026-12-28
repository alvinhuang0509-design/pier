// 仅在用户明确选择 api-key 模式时使用。上游地址固定，禁止重定向。
import { createHash } from 'node:crypto';
import { closeSync, constants, fstatSync, openSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

const BASE = 'https://api.openai.com/v1';
const KEY_FILE = join(homedir(), '.config', 'pier', 'openai-api-key');
export const DEFAULT_MODEL = 'gpt-5.4-mini';
const TTL_MS = 10 * 60_000;

export class OpenAIError extends Error {
  constructor(status, message, type = 'upstream_error') {
    super(message);
    this.reply = { status, body: { error: { message, type } } };
  }
}

function configError(message) {
  return new OpenAIError(503, message, 'configuration_error');
}

function readKey() {
  let key = process.env.OPENAI_API_KEY?.trim();
  let source = 'env:OPENAI_API_KEY';
  if (!key) {
    source = 'file:openai-api-key';
    let fd;
    try {
      fd = openSync(KEY_FILE, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
      const stat = fstatSync(fd);
      if (!stat.isFile() || stat.size > 4096 || (stat.mode & 0o077) || stat.uid !== process.getuid()) {
        throw configError('OpenAI 密钥文件须为本人所有的普通文件，权限请设为 600。');
      }
      key = readFileSync(fd, 'utf8').trim();
    } catch (error) {
      if (error instanceof OpenAIError) throw error;
      if (error.code !== 'ENOENT') throw configError('无法读取 OpenAI 密钥文件，请检查文件与权限后重试。');
    } finally {
      if (fd !== undefined) closeSync(fd);
    }
  }
  if (!key) throw configError('尚未配置 OpenAI API Key，请提供 OPENAI_API_KEY 或切回账号模式。');
  if (!/^[!-~]+$/.test(key) || key.length > 4096 || /[{}"]/.test(key)) {
    throw configError('OpenAI API Key 格式异常，请填写单行密钥。');
  }
  return { key, source };
}

// 错误体可能包含密钥片段或请求原文。仅返回本地生成的诊断。
function upstreamError(status, code) {
  const hints = {
    400: '请求参数与模型不兼容，请检查消息格式及模型支持的选项。',
    401: 'OpenAI 未接受 API Key，请更新密钥后重试。',
    403: 'OpenAI 拒绝访问，请检查项目权限和服务可用地区。',
    404: '未找到模型或无权使用，请检查模型 ID 和项目权限。',
    429: code === 'insufficient_quota' ? 'OpenAI 额度不足，请检查 API 账单与预算。' : 'OpenAI 限流，请稍后重试。',
  };
  return new OpenAIError(status, hints[status] ?? `OpenAI 请求失败（HTTP ${status}），请稍后重试。`);
}

export function transportError(error) {
  if (error instanceof OpenAIError) return error;
  if (error?.name === 'TimeoutError') return new OpenAIError(504, 'OpenAI 请求超时，请稍后重试。');
  return new OpenAIError(502, 'OpenAI 连接失败或响应不完整，请检查网络后重试。');
}

// 换密钥即丢弃旧目录和验证状态。并行的统计与目录请求共享一次读取。
let state;
function account() {
  let value;
  try { value = readKey(); }
  catch (error) { state = undefined; throw error; }
  const fingerprint = createHash('sha256').update(value.key).digest('hex');
  if (state?.fingerprint !== fingerprint) state = { fingerprint };
  return { ...value, state };
}

export function credentialHealth() {
  try {
    const { source, state: current } = account();
    const verified = !!current.verifiedAt && Date.now() - current.verifiedAt < TTL_MS;
    return {
      source, configured: true, ok: verified, verified_at: current.verifiedAt,
      verification: verified ? 'verified' : current.error ? 'failed' : 'unverified',
      error: current.error || (verified ? undefined : '密钥已配置，尚未验证。请刷新模型目录或发起对话。'),
    };
  } catch (error) {
    return { ok: false, configured: false, verification: 'unconfigured', error: transportError(error).message };
  }
}

async function request({ key, state: current }, path, options) {
  try {
    const response = await fetch(BASE + path, {
      ...options, redirect: 'error',
      headers: { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' },
    });
    if (!response.ok) {
      const body = await response.json().catch(() => null);
      throw upstreamError(response.status, body?.error?.code);
    }
    return response;
  } catch (error) {
    const safe = transportError(error);
    if (safe.reply.status === 401) {
      current.models = undefined;
      current.verifiedAt = undefined;
      current.error = safe.message;
    }
    throw safe;
  }
}

function verified(current) {
  current.verifiedAt = Date.now();
  current.error = undefined;
}

export async function fetchChatGPTModels() {
  const auth = account();
  const current = auth.state;
  if (current.models && Date.now() - current.fetchedAt < TTL_MS) return current.models;
  if (!current.pending) {
    current.pending = (async () => {
      const response = await request(auth, '/models', { signal: AbortSignal.timeout(10_000) });
      const body = await response.json();
      if (!Array.isArray(body?.data) || body.data.some(m => typeof m?.id !== 'string' || !m.id)) {
        throw new OpenAIError(502, 'OpenAI 模型目录格式异常，请稍后重试。');
      }
      // /models 不提供逐项的 Chat Completions 能力，不能把目录当成对话验证结果。
      current.models = body.data.map(({ id, created, owned_by }) => ({ id, object: 'model', created, owned_by }));
      current.fetchedAt = Date.now();
      verified(current);
      return current.models;
    })().catch(error => {
      const safe = transportError(error);
      if (!current.verifiedAt || Date.now() - current.verifiedAt >= TTL_MS) current.error = safe.message;
      throw safe;
    }).finally(() => { current.pending = undefined; });
  }
  const models = await current.pending;
  if (account().state !== current) throw configError('读取期间密钥已更新，请刷新目录。');
  return models;
}

export async function chatGPTCompletion(parsed, signal) {
  const auth = account();
  const body = { ...parsed };
  if (body.max_tokens != null && body.max_completion_tokens == null) body.max_completion_tokens = body.max_tokens;
  delete body.max_tokens;
  const response = await request(auth, '/chat/completions', { method: 'POST', body: JSON.stringify(body), signal });
  const type = response.headers.get('content-type') || '';
  if (body.stream) {
    if (!response.body || !type.startsWith('text/event-stream')) throw transportError();
    return { response, markVerified: () => verified(auth.state) };
  }
  const completion = await response.json();
  if (!Array.isArray(completion?.choices) || !completion.choices.length) throw transportError();
  verified(auth.state);
  return { completion };
}
