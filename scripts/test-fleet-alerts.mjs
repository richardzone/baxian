// Offline regression for fleet-core.js + fleet-worker.js with fake D1 and Resend; no network.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { pathToFileURL } from 'node:url';
import path from 'node:path';

const cf = new URL('../cloudflare/', import.meta.url);
const coreUrl = process.env.FLEET_CORE_PATH
  ? pathToFileURL(path.resolve(process.env.FLEET_CORE_PATH)).href
  : new URL('fleet-core.js', cf).href;
const { buildAlerts, buildStatuses, fmtTs, tenantEgress } = await import(coreUrl);
const inventory = {
  site: { fleet_domain: 'fleet.example.invalid', fleet_ingest_domain: 'fleet-ingest.example.invalid' },
  hosts: [{ name: 'test-node', status: 'live', ssh: 'test-node', stack: 'system-manager', host_key: 'ssh-ed25519 AAAA' }],
};
let now = 2000000000;
const raw = '@unit sing-box active\n@unit baxian-firewall active\n@end\n';
const healthy = (at) => ({ ok: true, source: 'push', collected_at: at, units: { 'sing-box': 'active', 'baxian-firewall': 'active' } });
const alerts = (s) => buildAlerts(inventory, { 'test-node': s }, now);
const rejection = (s) => alerts(s).find(a => a.key === 'test-node:rejected');

for (const [label, source, collected, at, expected] of [
  ['new rejection', 'push', now - 120, now - 60, true],
  ['same second', 'push', now - 60, now - 60, true],
  ['newer push', 'push', now, now - 60, false],
  ['newer local snapshot', 'mac', now, now - 60, true],
  ['expiry boundary', 'push', now - 1900, now - 1800, false],
]) {
  const r = rejection({ ...healthy(collected), source, rejected: { at, reason: 'invalid signature' } });
  assert.equal(!!r, expected, label);
  if (r) {
    assert.equal(r.sev, 'warn', label);
    assert.match(r.msg, /声称来自该节点、但未通过验签/);
  }
}
assert(!alerts(healthy(now - 1860)).some(a => a.key.endsWith(':offline')));
assert(alerts(healthy(now - 1861)).some(a => a.key.endsWith(':offline') && a.sev === 'crit'));
console.log('ok core rejection semantics and offline boundaries');

// 部署落后判定：直接比 outPath
{
  const X = '/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-system-manager';
  const Y = '/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-system-manager';
  const probe = (out) => '@unit sing-box active\n@unit baxian-firewall active\n@sm_profile ' + X + '\n@sm_activated ' + (now - 600) + '\n'
    + (out ? '@deployed_out ' + out + '\n@deployed_commit abc1234\n@deployed_dirty 0\n' : '') + '@end\n';
  const tg = { ref: 'def5678', evaluated_at: now - 300, targets: { 'test-node': X } };
  const run = (inv, out) => {
    const st = buildStatuses(inv, { 'test-node': { raw: probe(out), received_at: now - 30, source: 'push' } });
    return { state: st['test-node'].deploy?.state, behind: buildAlerts(inv, st, now).find(a => a.key === 'test-node:behind') };
  };
  let r = run({ ...inventory, targets: tg }, X);
  assert.equal(r.state, 'current'); assert(!r.behind);
  r = run({ ...inventory, targets: tg }, Y);
  assert.equal(r.state, 'behind'); assert.equal(r.behind?.sev, 'warn'); assert.match(r.behind.msg, /def5678/);
  r = run(inventory, Y);
  assert.equal(r.state, 'unknown'); assert(!r.behind);
  r = run({ ...inventory, targets: { ...tg, targets: {} } }, Y);
  assert.equal(r.state, 'unknown'); assert(!r.behind);
  r = run({ ...inventory, targets: tg }, null);
  assert.equal(r.state, undefined); assert(!r.behind);

  const at = (sec) => ({ ...inventory, targets: { ...tg, evaluated_at: sec } });
  const iso = (sec) => new Date(sec * 1000).toISOString().replace(/\.\d+Z$/, 'Z');
  const runAt = (inv, out, deployedSec, dirty = '0') => {
    const p = probe(out).replace('@deployed_dirty 0\n', `@deployed_dirty ${dirty}\n@deployed_time ${iso(deployedSec)}\n`);
    const st = buildStatuses(inv, { 'test-node': { raw: p, received_at: now - 30, source: 'push' } });
    return { state: st['test-node'].deploy?.state, behind: buildAlerts(inv, st, now).find(a => a.key === 'test-node:behind') };
  };
  r = runAt(at(now - 3600), Y, now - 600);
  assert.equal(r.state, 'unknown'); assert(!r.behind);
  r = runAt(at(now - 600), Y, now - 3600);
  assert.equal(r.state, 'behind'); assert(r.behind);
  r = runAt(at(now - 600), Y, now - 30 * 86400, '1');
  assert.equal(r.state, 'behind'); assert(r.behind);
  r = runAt(at(now - 3600), Y, now - 600, '1');
  assert.equal(r.state, 'unknown'); assert(!r.behind);
}
console.log('ok deploy behind compares outPath (current / behind / unknown)');

// vnstat 缺当月记录不按 0 计；baxian-vnstat 停止时告警
{
  const d = new Date(now * 1000);
  const y = d.getUTCFullYear(), m = d.getUTCMonth() + 1;
  const prev = m === 1 ? { year: y - 1, month: 12 } : { year: y, month: m - 1 };
  const vn = (months) => JSON.stringify({ interfaces: [{ name: 'eth0', created: { date: { year: 2026, month: 1, day: 1 } },
    traffic: { month: months.map(([date, tx]) => ({ date, tx, rx: 1 })) } }] });
  const inv = { hosts: [{ name: 'test-node', status: 'live', ssh: 'test-node', stack: 'system-manager', host_key: 'ssh-ed25519 AAAA',
                          provider: 'oracle', account: 'acct' }], quotas: { oracle_egress_tb_per_tenant: 10 } };
  const probe = (months, vnUnit) => '@unit sing-box active\n@unit baxian-firewall active\n@unit baxian-vnstat ' + vnUnit + '\n'
    + '@vnstat_src baxian\n@vnstat_json ' + vn(months) + '\n@end\n';
  const st = (r) => buildStatuses(inv, { 'test-node': { raw: r, received_at: now - 30, source: 'push' } });

  let s1 = st(probe([[prev, 9e12]], 'failed'));
  assert.equal(s1['test-node'].traffic.tx, null);
  let te = tenantEgress(inv, s1).acct;
  assert.deepEqual(te.missing, ['test-node']); assert.equal(te.tx, 0);
  let al = buildAlerts(inv, s1, now);
  assert.equal(al.find(a => a.key === 'test-node:unit-baxian-vnstat')?.sev, 'warn');
  assert.match(al.find(a => a.key === 'test-node:no-traffic')?.msg || '', /还没有本月/);

  s1 = st(probe([[prev, 9e12], [{ year: y, month: m }, 5e12]], 'active'));
  te = tenantEgress(inv, s1).acct;
  assert.equal(te.tx, 5e12); assert.deepEqual(te.missing, []);
  al = buildAlerts(inv, s1, now);
  assert(!al.some(a => a.key === 'test-node:unit-baxian-vnstat' || a.key === 'test-node:no-traffic'));
}
console.log('ok vnstat missing month is unknown, not 0; stopped baxian-vnstat warns');

// 出站限制表告警：仅页面 warn
{
  const inv = { hosts: [{ name: 'test-node', status: 'live', ssh: 'test-node', stack: 'system-manager', host_key: 'ssh-ed25519 AAAA' }] };
  const al = (eg) => buildAlerts(inv, buildStatuses(inv, { 'test-node': { raw: '@unit sing-box active\n@unit baxian-firewall active\n'
    + (eg == null ? '' : `@egress ${eg}\n`) + '@end\n', received_at: now - 30, source: 'push' } }), now)
    .filter(a => a.key === 'test-node:egress-guard');
  for (const eg of ['missing', 'uid-mismatch', 'unknown', 'weird']) {
    const a = al(eg);
    assert.equal(a.length, 1, eg); assert.equal(a[0].sev, 'warn', eg);
  }
  assert.match(al('missing')[0].msg, /没加载/);
  assert.match(al('uid-mismatch')[0].msg, /UID/);
  for (const eg of ['ok', 'off', 'inactive', null]) assert.equal(al(eg).length, 0, String(eg));
}
console.log('ok egress table alert is page-only warn');

// 无域名纯 IP 节点（protocols: ['REALITY']，无 @cert）不得触发证书缺失告警
{
  const ipInv = {
    hosts: [{
      name: 'ip-node', status: 'live', ssh: 'ip-node', stack: 'system-manager',
      domain: '', ip: '203.0.113.10', protocols: ['REALITY'], host_key: 'ssh-ed25519 AAAA',
    }],
  };
  const st = buildStatuses(ipInv, {
    'ip-node': { raw: '@unit sing-box active\n@unit baxian-firewall active\n@end\n', received_at: now - 30, source: 'push' },
  });
  const al = buildAlerts(ipInv, st, now);
  assert.equal(al.filter(a => a.key.includes('cert')).length, 0, 'IP-only REALITY host must not raise cert alerts');
}
console.log('ok IP-only REALITY host triggers no cert alerts');

// Worker 集成测试
let source = fs.readFileSync(new URL('fleet-worker.js', cf), 'utf8');
source = source.replace(/^import (\w+) from "([^"\n]+)";$/gm, (_, name) =>
  `const ${name} = ${JSON.stringify(name === 'inventoryText' ? JSON.stringify(inventory) : name === 'macReportsText' ? '{}' : '')};`);
source = source.replace('"./fleet-core.js"', JSON.stringify(coreUrl))
  .replace('"./fleet-sshsig.js"', JSON.stringify(new URL('fleet-sshsig.js', cf).href));
const { default: worker } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);

class FakeDB {
  reports = [{ host: 'test-node', received_at: now - 120, raw }];
  rejects = [];
  state = new Map();
  prepare(sql) {
    const db = this;
    return {
      args: [],
      bind(...args) { this.args = args; return this; },
      async first() {
        if (sql.startsWith('SELECT at FROM rejects')) return db.rejects.find(r => r.host === this.args[0]) || null;
        if (sql.startsWith('SELECT v FROM meta')) return { v: 'initialized' };
        throw new Error(`Unexpected first: ${sql}`);
      },
      async all() {
        if (sql.includes('FROM alert_state')) return { results: [...db.state.values()] };
        throw new Error(`Unexpected all: ${sql}`);
      },
      async run() {
        const [key, sev, host, msg, since] = this.args;
        if (sql.startsWith('CREATE TABLE')) return {};
        if (sql === 'SELECT host, received_at, raw FROM reports') return { results: db.reports };
        if (sql === 'SELECT host, at, reason FROM rejects') return { results: db.rejects };
        if (sql.startsWith('INSERT INTO rejects')) { db.rejects = [{ host: key, at: sev, reason: host }]; return {}; }
        if (sql.startsWith('INSERT INTO alert_state')) { db.state.set(key, { key, sev, host, msg, since }); return {}; }
        if (sql.startsWith('DELETE FROM alert_state')) { db.state.delete(key); return {}; }
        throw new Error(`Unexpected run: ${sql}`);
      },
    };
  }
  async batch(stmts) { const out = []; for (const s of stmts) out.push(await s.run()); return out; }
}

const db = new FakeDB();
const env = { DB: db, RESEND_API_KEY: 'fake-test-key', ALERT_FROM: 'test@example.invalid', ALERT_TO: 'test@example.invalid' };
const mails = [];
let mailStatus = 200;
const oldFetch = globalThis.fetch, oldNow = Date.now;
const cron = async () => { let pending; await worker.scheduled({}, env, { waitUntil(p) { pending = p; } }); await pending; };
const reject = async () => {
  const response = await worker.fetch(new Request('https://fleet-ingest.example.invalid/api/report', {
    method: 'POST', body: JSON.stringify({ host: 'test-node' }),
  }), env);
  assert.equal(response.status, 403);
};

try {
  Date.now = () => now * 1000;
  globalThis.fetch = async (url, options) => {
    assert.equal(url, 'https://api.resend.com/emails');
    mails.push(JSON.parse(options.body));
    return new Response('', { status: mailStatus });
  };
  for (let i = 0; i < 288; i++) {
    if (i % 2 === 0) await reject();
    else db.reports[0].received_at = now;
    await cron();
    now += 300;
  }
  assert.equal(mails.length, 0);
  assert.equal(db.state.size, 0);
  console.log('ok 288 Cron calls with alternating rejection/recovery send no mail');

  now += 1861;
  await reject();
  mailStatus = 429;
  await assert.rejects(cron, /Resend HTTP 429/);
  assert.equal(db.state.size, 0);
  mailStatus = 200;
  await cron();
  assert.match(mails.at(-1).subject, /离线/);
  assert.deepEqual([...db.state.keys()], ['test-node:offline']);
  const count = mails.length;
  now += 1800;
  await cron();
  await reject();
  await cron();
  assert.equal(mails.length, count);
  db.reports[0].received_at = ++now;
  await cron();
  assert.equal(mails.length, count + 1);
  assert.match(mails.at(-1).subject, /已恢复/);
  console.log('ok real offline, failed-send retry, stable offline key and recovery');

  // 页面域名 Access JWT fail-closed：非 GET/HEAD -> 405，缺头 / 空 kid / 缺 kid -> 403（且不触发 fetch）
  const dashEnv = {
    ...env,
    ACCESS_TEAM: 'https://demo.cloudflareaccess.com',
    ACCESS_AUD: '0'.repeat(64),
  };
  let jwksFetched = 0;
  globalThis.fetch = async () => { jwksFetched++; return new Response('{"keys":[]}', { status: 200 }); };
  const b64url = (obj) => Buffer.from(JSON.stringify(obj)).toString('base64url');

  const rPost = await worker.fetch(new Request('https://fleet.example.invalid/api/status', { method: 'POST' }), dashEnv);
  assert.equal(rPost.status, 405, 'non-GET on dashboard must return 405');

  const rNoHdr = await worker.fetch(new Request('https://fleet.example.invalid/api/status'), dashEnv);
  assert.equal(rNoHdr.status, 403, 'missing cf-access-jwt-assertion must return 403');

  const jwtEmptyKid = `${b64url({ alg: 'RS256', kid: '' })}.${b64url({ aud: [dashEnv.ACCESS_AUD], iss: dashEnv.ACCESS_TEAM, exp: now + 600 })}.sig`;
  const rEmptyKid = await worker.fetch(
    new Request('https://fleet.example.invalid/api/status', { headers: { 'cf-access-jwt-assertion': jwtEmptyKid } }),
    dashEnv,
  );
  assert.equal(rEmptyKid.status, 403, 'empty kid JWT must return 403');

  const jwtMissingKid = `${b64url({ alg: 'RS256' })}.${b64url({ aud: [dashEnv.ACCESS_AUD], iss: dashEnv.ACCESS_TEAM, exp: now + 600 })}.sig`;
  const rMissingKid = await worker.fetch(
    new Request('https://fleet.example.invalid/api/status', { headers: { 'cf-access-jwt-assertion': jwtMissingKid } }),
    dashEnv,
  );
  assert.equal(rMissingKid.status, 403, 'missing kid JWT must return 403');
  assert.equal(jwksFetched, 0, 'invalid/empty kid must fail closed before fetching JWKS');
  console.log('ok dashboard Access JWT fail-closed (missing header, empty/missing kid, non-GET)');

  // fmtTs 对非法/越界时间戳返回 —，不得抛出 RangeError
  for (const badTs of [null, undefined, 0, -1, NaN, Infinity, 1e20, 'not-a-number']) {
    assert.equal(fmtTs(badTs), '—', `fmtTs(${String(badTs)}) must return —`);
  }
  console.log('ok fmtTs guards invalid and out-of-range timestamps');

  // /api/report 对未知节点与坏签名返回统一 403 Forbidden（避免节点名枚举）
  const rUnk = await worker.fetch(new Request('https://FLEET-INGEST.example.invalid/api/report', {
    method: 'POST',
    body: JSON.stringify({ host: 'no-such-host' }),
  }), env);
  assert.equal(rUnk.status, 403);
  assert.equal(await rUnk.text(), 'Forbidden');

  const rBadSig = await worker.fetch(new Request('https://fleet-ingest.example.invalid/api/report', {
    method: 'POST',
    body: JSON.stringify({ host: 'test-node' }),
  }), env);
  assert.equal(rBadSig.status, 403);
  assert.equal(await rBadSig.text(), 'Forbidden');
  console.log('ok /api/report returns uniform 403 Forbidden and matches ingest host case-insensitively');

  // /api/report 非对象 JSON 请求体（null / [] / "str" / 123）必须返回 400，而不是 500 TypeError
  for (const badBody of ['null', '[]', '"hello"', '123']) {
    const rBad = await worker.fetch(new Request('https://fleet-ingest.example.invalid/api/report', {
      method: 'POST',
      body: badBody,
    }), env);
    assert.equal(rBad.status, 400, `/api/report body=${badBody} must return 400`);
  }
  console.log('ok /api/report rejects null and non-object JSON bodies with 400');
} finally {
  globalThis.fetch = oldFetch;
  Date.now = oldNow;
}
