// 账号授权、刷新、模型选择均交给官方 Codex。这里只接收公开协议的状态和文本。
import { spawn, execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { constants, accessSync, mkdtempSync, rmSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { createInterface } from 'node:readline';
import { OpenAIError } from './chatgpt-wire.mjs';

// 和菜单栏使用相同的客户端顺序。ChatGPT 自带客户端会随应用更新，
// 旧的全局或 Pier 私有安装可能只认识一小部分当前模型。
const bundled = ['/Applications', join(homedir(), 'Applications')].flatMap(root => {
  const dir = join(root, 'ChatGPT.app/Contents/Resources/codex-cli');
  return [join(dir, 'bin/codex'), join(dir, 'CodexCLI.app/Contents/MacOS/codex')];
});
const paths = [
  ...bundled,
  join(homedir(), '.config/pier/tools/node_modules/.bin/codex'),
  '/opt/homebrew/bin/codex', '/usr/local/bin/codex',
  '/Applications/Codex.app/Contents/Resources/codex',
  join(homedir(), 'Applications/Codex.app/Contents/Resources/codex'),
  join(dirname(process.execPath), 'codex'),
];
function executable(file) {
  try { accessSync(file, constants.X_OK); return true; } catch { return false; }
}

export function resolveCodexClient(available = executable, override = process.env.PIER_CODEX_BIN) {
  // 显式指定路径时禁止静默切到另一个客户端或账号。
  return (override ? [override] : paths).find(available);
}

const config = [
  'model_provider="openai"', 'web_search="disabled"', 'history.persistence="none"',
  'analytics.enabled=false', 'project_doc_max_bytes=0', 'approval_policy="never"',
  ...['apps', 'plugins', 'shell_tool', 'multi_agent', 'hooks', 'unified_exec',
    'code_mode_host', 'skill_search', 'memories', 'shell_snapshot', 'image_generation']
    .map(name => 'features.' + name + '=false'),
].flatMap(setting => ['-c', setting]);

function fault(message, code = 'codex_error', status = 503) {
  return new OpenAIError(status, message, code);
}

function environment() {
  // launchd 不继承终端网络设置。只接受系统已启用的本机代理，不猜测端口。
  const env = { HOME: homedir(), PATH: dirname(process.execPath) + ':/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin' };
  for (const [key, value] of Object.entries(process.env)) {
    if (/^(?:https?_proxy|all_proxy|no_proxy|lang|tmpdir|codex_home|ssl_cert_file)$/i.test(key)) env[key] = value;
  }
  if (process.platform === 'darwin' && !env.https_proxy && !env.HTTPS_PROXY && !env.ALL_PROXY && !env.all_proxy) {
    try {
      const network = execFileSync('/usr/sbin/scutil', ['--proxy'], { encoding: 'utf8', timeout: 1000 });
      const port = Number(network.match(/HTTPSPort\s*:\s*(\d+)/)?.[1]);
      if (/HTTPSEnable\s*:\s*1\b/.test(network) && /HTTPSProxy\s*:\s*(127\.0\.0\.1|localhost)\s/m.test(network)
          && port > 0 && port <= 65535) {
        env.https_proxy = 'http://127.0.0.1:' + port;
        env.no_proxy ||= '127.0.0.1,localhost,::1';
      }
    } catch { /* 系统无显式代理时使用客户端默认网络 */ }
  }
  return env;
}

// 每次运行独立的临时工作目录。取消、超时或协议异常时回收本次启动的整个子进程组。
async function run(binary, args, signal, handle) {
  signal.throwIfAborted();
  if (!binary) throw fault('未找到 Codex，请在 ChatGPT 详情页安装。', 'missing_cli');
  const cwd = mkdtempSync(join(tmpdir(), 'pier-chat-'));
  let child;
  const stop = () => {
    if (!child?.pid || child.exitCode !== null || child.signalCode !== null) return;
    try { process.kill(-child.pid, 'SIGTERM'); } catch { child.kill(); }
  };
  try {
    child = spawn(binary, [...args, ...config], {
      cwd, detached: true, env: environment(), stdio: ['pipe', 'pipe', 'ignore'],
    });
    const exit = new Promise(resolve => {
      child.once('error', () => resolve(-1));
      child.once('close', code => resolve(code));
    });
    child.stdin.on('error', () => {}); // 进程提前退出由下方协议结束检查处理
    signal.addEventListener('abort', stop, { once: true });
    process.once('exit', stop);
    const lines = createInterface({ input: child.stdout, crlfDelay: Infinity });
    try {
      const value = await handle(child.stdin, lines, exit);
      signal.throwIfAborted();
      return value;
    } finally { lines.close(); }
  } catch (err) {
    signal.throwIfAborted();
    if (err instanceof OpenAIError) throw err;
    throw fault('无法读取 Codex 响应，请检查安装版本并重试。');
  } finally {
    signal.removeEventListener('abort', stop);
    process.removeListener('exit', stop);
    stop();
    rmSync(cwd, { recursive: true, force: true });
  }
}

const loginError = '请在 ChatGPT 详情页使用 ChatGPT 账号登录 Codex。';
let checking, listing;
async function inspect(withModels, signal, binary = resolveCodexClient()) {
  return run(binary, ['app-server', '--stdio'], signal, async (stdin, lines) => {
    let next = 0;
    const send = (method, params, id) => stdin.write(JSON.stringify({ method, params, id }) + '\n');
    const iterator = lines[Symbol.asyncIterator]();
    async function request(method, params) {
      send(method, params, ++next);
      for (;;) {
        const { value, done } = await iterator.next();
        if (done) throw fault('Codex 已退出，请检查版本和网络后重试。');
        const event = JSON.parse(value);
        if (event.method || event.id !== next) continue;
        if (event.error) throw fault('Codex 无法读取账号或模型，请检查登录状态和网络。');
        return event.result;
      }
    }
    await request('initialize', { clientInfo: { name: 'pier', title: 'Pier', version: '1.7.1' } });
    send('initialized', {});
    const { account } = await request('account/read', { refreshToken: false });
    if (!account) throw fault(loginError, 'login_required');
    if (account.type !== 'chatgpt') throw fault('Codex 当前未使用 ChatGPT 账号。请切换登录方式后重试。', 'wrong_login');
    const source = bundled.includes(binary) ? 'ChatGPT 内置 Codex' : '独立 Codex';
    const credential = { source, ok: true, configured: true, verification: 'signed_in' };
    if (!withModels) return { credential };
    let cursor;
    const models = [];
    do {
      const page = await request('model/list', { limit: 100, includeHidden: false, cursor });
      for (const m of page.data) {
        if (m.hidden || typeof m.model !== 'string' || !m.model) continue;
        models.push({ id: m.model, name: m.displayName || m.model, isDefault: m.isDefault === true });
      }
      cursor = page.nextCursor;
    } while (cursor);
    return { models, credential };
  });
}

export async function codexHealth() {
  try {
    checking ??= inspect(false, AbortSignal.timeout(4500)).finally(() => { checking = undefined; });
    return (await checking).credential;
  } catch (err) {
    return { source: 'Codex', ok: false, configured: false, verification: err.reply?.body.error.type ?? 'codex_error',
      error: err instanceof OpenAIError ? err.message : '检查 Codex 登录超时，请重试。' };
  }
}

export function codexCatalog() {
  return listing ??= inspect(true, AbortSignal.timeout(12000))
    .catch(error => {
      if (error.name === 'TimeoutError') throw fault('读取 Codex 模型目录超时，请检查网络后重试。', 'codex_error', 504);
      throw error;
    }).finally(() => { listing = undefined; });
}

export function selectModel(models, requested) {
  return requested === 'auto' ? models?.find(m => m.isDefault)?.id || models?.[0]?.id : requested;
}

function promptFor(input) {
  const invalid = () => fault('账号模式仅支持文本对话，请移除工具、附件和其他不支持的生成参数。', 'invalid_request_error', 400);
  if (input.tools?.length || input.functions || input.tool_choice && input.tool_choice !== 'none'
      || input.n != null && input.n !== 1 || input.response_format && input.response_format.type !== 'text'
      || input.max_tokens != null || input.max_completion_tokens != null || input.temperature != null
      || input.top_p != null || input.stop != null) throw invalid();
  const messages = input.messages.map(({ role, content, tool_calls }) => {
    if (!['system', 'developer', 'user', 'assistant'].includes(role) || tool_calls) throw invalid();
    if (Array.isArray(content)) content = content.map(part => {
      if (part?.type !== 'text' || typeof part.text !== 'string') throw invalid();
      return part.text;
    }).join('\n');
    if (typeof content !== 'string') throw invalid();
    return { role, content };
  });
  if (messages.at(-1).role !== 'user' || !messages.at(-1).content.trim()) {
    throw fault('最后一条消息须为非空用户文本。', 'invalid_request_error', 400);
  }
  return 'Respond only with the assistant reply to the last user message of this JSON conversation. ' +
    'Honor the message roles. Do not use tools or inspect the computer.\n' + JSON.stringify(messages);
}

function failed(reason) {
  if (/usage limit|rate limit|quota|429/i.test(reason)) return fault('ChatGPT 达到用量限制，请稍后重试。', 'rate_limit_error', 429);
  if (/401|unauthorized|log in|sign in|authentication/i.test(reason)) return fault(loginError, 'login_required');
  return fault('Codex 对话失败，请检查网络、账号额度及模型权限后重试。', 'upstream_error', 502);
}

// exec 支持忽略个人工具配置。对话只经标准输入传递，不放在进程参数、工作文件或日志中。
async function generate(binary, model, prompt, signal) {
  return run(binary, ['exec', '--ignore-user-config', '--ephemeral', '--skip-git-repo-check',
    '--json', '--sandbox', 'read-only', '--model', model, '-'], signal, async (stdin, lines, exit) => {
    stdin.end(prompt);
    let answer, complete = false, usage;
    for await (const line of lines) {
      const event = JSON.parse(line);
      if (event.type === 'turn.failed') throw failed(event.error?.message);
      if (event.type === 'item.completed' && event.item?.type === 'agent_message' && event.item.phase !== 'commentary') {
        answer = event.item.text;
      }
      if (event.type === 'turn.completed') {
        complete = true;
        const u = event.usage;
        if (Number.isInteger(u?.input_tokens) && Number.isInteger(u.output_tokens)) {
          usage = { prompt_tokens: u.input_tokens, completion_tokens: u.output_tokens, total_tokens: u.input_tokens + u.output_tokens };
        }
      }
    }
    if (await exit !== 0 || !complete || typeof answer !== 'string' || !answer) throw failed();
    return { answer, usage };
  });
}

export async function codexCompletion(input, signal) {
  const prompt = promptFor(input);
  // 目录检查和执行固定用同一个客户端，即使此时应用正好被更新。
  const binary = resolveCodexClient();
  const { models } = await inspect(true, signal, binary);
  const model = selectModel(models, input.model);
  if (!models.length) throw fault('Codex 未列出可用模型，请检查账号权限后刷新。');
  if (!models.some(m => m.id === model)) throw fault('当前账号未列出此模型，请从模型目录中选择。', 'invalid_request_error', 400);
  const meta = { id: 'chatcmpl-' + randomUUID(), created: Math.floor(Date.now() / 1000), model };
  if (!input.stream) {
    const { answer, usage } = await generate(binary, model, prompt, signal);
    return { model, completion: { ...meta, object: 'chat.completion', usage,
      choices: [{ index: 0, message: { role: 'assistant', content: answer }, finish_reason: 'stop' }] } };
  }
  // CLI 按消息返回最终文本，绝不把推理、进度或尚未确认成功的片段当作答案。
  const stream = new ReadableStream({
    async start(controller) {
      const encoder = new TextEncoder();
      const push = data => controller.enqueue(encoder.encode('data: ' + data + '\n\n'));
      const chunk = (choices, usage) => push(JSON.stringify({ ...meta, object: 'chat.completion.chunk', choices, usage }));
      try {
        chunk([{ index: 0, delta: { role: 'assistant' }, finish_reason: null }]);
        const { answer, usage } = await generate(binary, model, prompt, signal);
        chunk([{ index: 0, delta: { content: answer }, finish_reason: null }]);
        chunk([{ index: 0, delta: {}, finish_reason: 'stop' }]);
        if (input.stream_options?.include_usage && usage) chunk([], usage);
        push('[DONE]');
        controller.close();
      } catch (error) { controller.error(error); }
    },
  });
  return { model, response: new Response(stream) };
}
