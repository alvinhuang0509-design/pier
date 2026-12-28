#!/usr/bin/env node
/**
 * WorkBuddy 上游 401 只读诊断：区分「token 失效」与「请求头不匹配」。
 * 不打印任何 token 原文，只打印状态码、响应摘要与头名列表。
 *
 * 用法：node bin/diagnose-workbuddy.mjs
 */
import { resolveWorkBuddyCredential, buildWorkBuddyHeaders, prepareWorkBuddyBody, chatBaseOf } from '../lib/workbuddy-wire.mjs';

const cred = await resolveWorkBuddyCredential();
const base = chatBaseOf(cred);
console.log('凭据来源:', cred.source);
console.log('domain  :', cred.domain, '→ base:', base);
console.log('uid     :', cred.uid || '(空)');
console.log('token   :', cred.accessToken.length, '字符, 过期:', new Date(cred.expiresAtMs).toISOString());
console.log('');

const body = prepareWorkBuddyBody(JSON.stringify({
  model: 'auto',
  messages: [{ role: 'user', content: '只回复 ok' }],
}));

async function probe(label, url, headers, bodyStr) {
  try {
    const resp = await fetch(url, {
      method: bodyStr ? 'POST' : 'GET',
      headers,
      ...(bodyStr ? { body: bodyStr } : {}),
      signal: AbortSignal.timeout(15000),
    });
    const text = (await resp.text()).slice(0, 180).replace(/\s+/g, ' ');
    console.log(`${label.padEnd(34)} HTTP ${resp.status}  ${text}`);
    return resp.status;
  } catch (e) {
    console.log(`${label.padEnd(34)} ERR  ${e.message}`);
    return 0;
  }
}

// 1) 只读端点：token 有效性基准（不依赖 chat 路由的身份头）
const h = buildWorkBuddyHeaders(cred);
await probe('GET /v3/config (UA=CLI)', `${base}/v3/config`, { ...h, 'User-Agent': 'CLI/2.63.2 CodeBuddy/2.63.2' });

const common = {
  Accept: 'application/json, text/plain, */*',
  'X-Requested-With': 'XMLHttpRequest',
  'Content-Type': 'application/json',
  'X-CodeBuddy-Request': '1',
  'Accept-Language': 'zh-CN',
  Authorization: `Bearer ${cred.accessToken}`,
};
const conv = {
  'X-Conversation-ID': crypto.randomUUID(),
  'X-Conversation-Request-ID': crypto.randomUUID(),
  'X-Root-Request-ID': crypto.randomUUID(),
  'X-Conversation-Message-ID': crypto.randomUUID(),
};
const attr = {
  'X-Agent-Purpose': 'conversation',
  'X-IDE-Name': 'WorkBuddy',
  'X-IDE-Type': 'WorkBuddy',
  'X-IDE-Version': '5.8.3',
  'X-Product': 'WorkBuddy',
};
const userHeaders = cred.uid ? { 'X-User-Id': cred.uid } : { 'X-No-User-Id': '1' };
const domainHeaders = cred.domain ? { 'X-Domain': cred.domain } : { 'X-No-Department-Info': '1' };
const origin = 'https://www.codebuddy.cn';
const chatUrl = `${base}/v2/chat/completions`;

// 2) 当前完整头（与 lib/workbuddy-wire.mjs 一致）
await probe('POST chat 当前完整头', chatUrl, {
  ...common, ...conv, ...attr, ...userHeaders, ...domainHeaders,
  'X-No-Enterprise-Id': '1',
  'X-Private-Data': 'true',
  Origin: origin,
  Referer: `${origin}/`,
  'User-Agent': 'CLI/2.63.2 CodeBuddy/2.63.2',
  'X-Machine-ID': h['X-Machine-ID'],
  'X-Session-ID': h['X-Session-ID'],
}, body);

// 3) 变体：PRODUCT_UA（桌面 App 渠道）
await probe('POST chat PRODUCT_UA', chatUrl, {
  ...common, ...conv, ...attr, ...userHeaders, ...domainHeaders,
  'X-No-Enterprise-Id': '1', 'X-Private-Data': 'true',
  Origin: origin, Referer: `${origin}/`,
  'User-Agent': 'WorkBuddy/5.8.3 WorkBuddy/5.8.3 CLI/2.161.0',
  'X-Machine-ID': h['X-Machine-ID'], 'X-Session-ID': h['X-Session-ID'],
}, body);

// 4) 变体：Origin=www.workbuddy.cn
const origin2 = 'https://www.workbuddy.cn';
await probe('POST chat Origin=workbuddy.cn', chatUrl, {
  ...common, ...conv, ...attr, ...userHeaders, ...domainHeaders,
  'X-No-Enterprise-Id': '1', 'X-Private-Data': 'true',
  Origin: origin2, Referer: `${origin2}/`,
  'User-Agent': 'CLI/2.63.2 CodeBuddy/2.63.2',
  'X-Machine-ID': h['X-Machine-ID'], 'X-Session-ID': h['X-Session-ID'],
}, body);

// 5) 变体：无设备头 / 无 X-Private-Data
await probe('POST chat 无设备头/PrivateData', chatUrl, {
  ...common, ...conv, ...attr, ...userHeaders, ...domainHeaders,
  'X-No-Enterprise-Id': '1',
  Origin: origin, Referer: `${origin}/`,
  'User-Agent': 'CLI/2.63.2 CodeBuddy/2.63.2',
}, body);

console.log('');
console.log('判读：若 GET /v3/config 也是 401 → token/账号已失效，需重新登录 WorkBuddy 并刷新凭据；');
console.log('      若 /v3/config 是 200 而某个 POST 变体 200 → 把对应头差异同步到 workbuddy-wire.mjs。');
