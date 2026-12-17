// 回归：订阅 TOKEN 为空 / 太短 / 被发布成 "null" 时，订阅绝不能变成公开。
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { gzipSync } from 'node:zlib';
import { pathToFileURL } from 'node:url';

const repo = new URL('../', import.meta.url);
const workerPath = process.env.SUB_WORKER_PATH
  ? path.resolve(process.env.SUB_WORKER_PATH) : new URL('cloudflare/sub-worker.js', repo).pathname;
const { default: worker } = await import(pathToFileURL(workerPath).href);

const body = gzipSync(Buffer.from('{"outbounds":[]}')).toString('base64');
const good = 'a'.repeat(32);
const status = async (urlPath, env) =>
  (await worker.fetch(new Request(`https://sub.example.invalid${urlPath}`), { SUB_SINGBOX_0: body, ...env })).status;

assert.equal(await status(`/${good}/singbox`, { TOKEN: good }), 200, 'correct 32-char token');
assert.equal(await status(`/${'b'.repeat(32)}/singbox`, { TOKEN: good }), 404, 'wrong token');
assert.equal(await status('//singbox', {}), 404, 'TOKEN unset, empty path token');
assert.equal(await status('//singbox', { TOKEN: '' }), 404, 'TOKEN empty');
assert.equal(await status('/null/singbox', { TOKEN: 'null' }), 404, 'TOKEN published as "null"');
assert.equal(await status('/abc/singbox', { TOKEN: 'abc' }), 404, 'TOKEN too short');
assert.equal(await status(`/${good}/nosuch`, { TOKEN: good }), 404, 'unknown kind');
assert.equal(await status(`/${good}/singbox/extra`, { TOKEN: good }), 404, 'extra path segments rejected');
assert.equal(await status(`/${good}/singbox/`, { TOKEN: good }), 404, 'trailing slash rejected');
console.log('ok sub-worker rejects empty / short / "null" TOKEN and extra segments');

const publish = fs.readFileSync(process.env.PUBLISH_SH || new URL('scripts/publish-subscriptions.sh', repo), 'utf8');
const m = publish.match(/^TOKEN=\$\(jq (-\w+) '?([^'<]+?)'? <<<"\$admin_json"\)/m);
assert(m, 'publish-subscriptions.sh: TOKEN=$(jq ...) line not found');
const take = (json) => {
  try { return execFileSync('jq', [m[1], m[2]], { input: json, encoding: 'utf8' }).trim(); }
  catch { return null; }
};
assert.equal(take(JSON.stringify({ subscription_token: good })), good, 'valid token passes');
const goodMixed = 'Ab09_-'.repeat(6);
assert.equal(take(JSON.stringify({ subscription_token: goodMixed })), goodMixed, 'valid url-safe token passes');
assert.equal(take('{}'), null, 'missing field must stop publishing');
assert.equal(take(JSON.stringify({ subscription_token: null })), null, 'null must stop publishing');
assert.equal(take(JSON.stringify({ subscription_token: '' })), null, 'empty must stop publishing');
assert.equal(take(JSON.stringify({ subscription_token: 'short' })), null, 'short must stop publishing');
assert.equal(take(JSON.stringify({ subscription_token: 12345678901234567890123456789012 })), null, 'number must stop publishing');
assert.equal(take(JSON.stringify({ subscription_token: `${'a'.repeat(16)}/${'b'.repeat(16)}` })), null, 'slash in token must stop publishing');
assert.equal(take(JSON.stringify({ subscription_token: `${'a'.repeat(16)}"${'b'.repeat(16)}` })), null, 'quote in token must stop publishing');
assert.equal(take(JSON.stringify({ subscription_token: `${'a'.repeat(16)} ${'b'.repeat(16)}` })), null, 'space in token must stop publishing');
assert.equal(take(JSON.stringify({ subscription_token: `${'a'.repeat(16)}\n${'b'.repeat(16)}` })), null, 'newline in token must stop publishing');
console.log('ok publish-subscriptions.sh refuses missing / null / short / unsafe-char token');

// 验证三处 curl -K - 脚本都定义了 curl_cfg_escape 且正确转义 \ 与 "、拒绝换行控制字符
const bashBin = fs.existsSync('/bin/bash') ? '/bin/bash' : 'bash';
for (const rel of [
  'scripts/publish-subscriptions.sh',
  'scripts/publish-fleet-dashboard.sh',
  'scripts/set-fleet-alert-key.sh',
]) {
  const src = fs.readFileSync(new URL(rel, repo), 'utf8');
  const fnMatch = src.match(/^curl_cfg_escape\(\) \{[\s\S]*?^\}/m);
  assert(fnMatch, `${rel}: curl_cfg_escape() not found`);
  const escaped = execFileSync(bashBin, ['-c', `${fnMatch[0]}\ncurl_cfg_escape "$1"`, '_', 'ab\\cd"ef'], { encoding: 'utf8' });
  assert.equal(escaped, 'ab\\\\cd\\"ef', `${rel}: backslash and quote must be escaped`);
  for (const bad of ['line1\nline2', 'line1\rline2']) {
    let failed = false;
    try {
      execFileSync(bashBin, ['-c', `${fnMatch[0]}\ncurl_cfg_escape "$1"`, '_', bad], { stdio: 'pipe' });
    } catch {
      failed = true;
    }
    assert(failed, `${rel}: control char must be rejected`);
  }
}
console.log('ok curl_cfg_escape escapes backslash/quote and rejects CR/LF across all 3 scripts');
