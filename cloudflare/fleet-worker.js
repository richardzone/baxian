// baxian fleet 仪表盘 Worker（可选扩展，零硬编码）
//
// 两个域名，职责分开（由 fleet.yaml 的 site.fleet_domain 与 site.fleet_ingest_domain 配置）：
//   <fleet_domain>         页面和 /api/status。前面是 Cloudflare Access，这里再校验 Access JWT（fail closed）
//   <fleet_ingest_domain>  只有 POST /api/report：节点每 5 分钟 SSHSIG 签名上报
//   Cron（*/5）            算提醒，严重提醒出现 / 消失时用 Resend 发邮件（可选）
//
// 绑定：DB（D1）、RESEND_API_KEY（加密变量，可选）、ACCESS_TEAM / ACCESS_AUD / INGEST_HOST / DASHBOARD_URL / ALERT_FROM / ALERT_TO

import { buildAlerts, buildStatuses, fmtTs } from "./fleet-core.js";
import { b64ToBytes, verifySshsig } from "./fleet-sshsig.js";
import coreJs from "./fleet-core.js.txt";
import uiJs from "./fleet-ui.js.txt";
import css from "./fleet.css";
import indexHtml from "./index.html";
import inventoryText from "./inventory.json.txt";
import macReportsText from "./mac-reports.json.txt";

const INVENTORY = JSON.parse(inventoryText);
const MAC_REPORTS = JSON.parse(macReportsText);
const MAX_BODY = 64 * 1024;
const MAX_SKEW_S = 600;

const enc = new TextEncoder();

// ── Access JWT（页面域名的第二道防线）────────────────────────

const JWKS_TTL_MS = 10 * 60 * 1000;
let jwksCache = { at: 0, team: "", keys: [] };

function b64urlJson(s) {
  return JSON.parse(new TextDecoder().decode(b64ToBytes(s)));
}

async function getKeys(team, force = false) {
  if (!force && jwksCache.team === team && Date.now() - jwksCache.at < JWKS_TTL_MS) return jwksCache.keys;
  const res = await fetch(`${team}/cdn-cgi/access/certs`, { cf: { cacheTtl: 300 } });
  if (!res.ok) throw new Error(`certs HTTP ${res.status}`);
  const { keys } = await res.json();
  jwksCache = { at: Date.now(), team, keys: keys || [] };
  return jwksCache.keys;
}

async function verifyAccessJwt(token, team, aud) {
  const parts = token.split(".");
  if (parts.length !== 3) return null;
  const header = b64urlJson(parts[0]);
  const claims = b64urlJson(parts[1]);
  if (header.alg !== "RS256" || typeof header.kid !== "string" || header.kid.length === 0) return null;
  let jwk = (await getKeys(team)).find((k) => k.kid === header.kid);
  if (!jwk) jwk = (await getKeys(team, true)).find((k) => k.kid === header.kid);
  if (!jwk) return null;
  const key = await crypto.subtle.importKey("jwk", jwk, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["verify"]);
  const ok = await crypto.subtle.verify("RSASSA-PKCS1-v1_5", key, b64ToBytes(parts[2]), enc.encode(`${parts[0]}.${parts[1]}`));
  if (!ok) return null;
  const now = Math.floor(Date.now() / 1000);
  const auds = Array.isArray(claims.aud) ? claims.aud : [claims.aud];
  if (!auds.includes(aud) || claims.iss !== team) return null;
  if (typeof claims.exp !== "number" || claims.exp < now) return null;
  if (typeof claims.nbf === "number" && claims.nbf > now + 60) return null;
  return claims;
}

const SECURITY_HEADERS = {
  "cache-control": "private, no-store",
  "x-robots-tag": "noindex, nofollow",
  "x-content-type-options": "nosniff",
  "referrer-policy": "no-referrer",
  "x-frame-options": "DENY",
  "content-security-policy": "default-src 'none'; style-src 'self'; script-src 'self'; connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
};

const respond = (body, status, type) => new Response(body, { status, headers: { "content-type": type, ...SECURITY_HEADERS } });
const text = (body, status = 200) => respond(body, status, "text/plain; charset=utf-8");
const json = (obj, status = 200) => respond(JSON.stringify(obj), status, "application/json; charset=utf-8");

// ── D1 ──────────────────────────────────────────────────

let schemaReady = false;
async function ensureSchema(db) {
  if (schemaReady) return;
  await db.batch([
    db.prepare("CREATE TABLE IF NOT EXISTS reports (host TEXT PRIMARY KEY, ts INTEGER NOT NULL, received_at INTEGER NOT NULL, raw TEXT NOT NULL)"),
    db.prepare("CREATE TABLE IF NOT EXISTS alert_state (key TEXT PRIMARY KEY, sev TEXT NOT NULL, host TEXT NOT NULL, msg TEXT NOT NULL, since INTEGER NOT NULL)"),
    db.prepare("CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT NOT NULL)"),
    db.prepare("CREATE TABLE IF NOT EXISTS rejects (host TEXT PRIMARY KEY, at INTEGER NOT NULL, reason TEXT NOT NULL)"),
  ]);
  schemaReady = true;
}

async function loadReports(db) {
  await ensureSchema(db);
  const [reports, rejects] = await db.batch([
    db.prepare("SELECT host, received_at, raw FROM reports"),
    db.prepare("SELECT host, at, reason FROM rejects"),
  ]);
  const out = {};
  for (const [h, r] of Object.entries(MAC_REPORTS)) out[h] = { ...r, source: "mac" };
  for (const r of reports.results) out[r.host] = { raw: r.raw, received_at: r.received_at, source: "push" };
  for (const r of rejects.results) (out[r.host] ??= {}).rejected = { at: r.at, reason: r.reason };
  return out;
}

async function recordReject(db, host, reason) {
  const now = Math.floor(Date.now() / 1000);
  await ensureSchema(db);
  const last = await db.prepare("SELECT at FROM rejects WHERE host = ?1").bind(host).first();
  if (last && now - last.at < 600) return;
  await db.prepare("INSERT INTO rejects (host, at, reason) VALUES (?1, ?2, ?3) ON CONFLICT(host) DO UPDATE SET at = excluded.at, reason = excluded.reason")
    .bind(host, now, reason).run();
}

// ── 上报 ────────────────────────────────────────────────

async function handleReport(request, env) {
  if (request.method !== "POST") return text("Not Found", 404);
  const len = +(request.headers.get("content-length") || 0);
  if (len > MAX_BODY) return text("too large", 413);
  const body = new Uint8Array(await request.arrayBuffer());
  if (body.length > MAX_BODY) return text("too large", 413);
  const sig = request.headers.get("x-fleet-signature") || "";

  let payload;
  try {
    payload = JSON.parse(new TextDecoder().decode(body));
  } catch {
    return text("bad json", 400);
  }
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return text("bad json", 400);
  }
  const host = (INVENTORY.hosts || []).find((h) => h.name === payload.host);
  if (!host || !host.host_key) return text("Forbidden", 403);
  let ok = false;
  try {
    ok = await verifySshsig(sig, body, host.host_key);
  } catch (err) {
    console.log("sshsig error", payload.host, String(err));
  }
  if (!ok) {
    await recordReject(env.DB, host.name, "签名和 fleet.yaml 里的 host_key 对不上");
    return text("Forbidden", 403);
  }

  const now = Math.floor(Date.now() / 1000);
  const ts = parseInt(payload.ts, 10);
  if (!Number.isFinite(ts) || Math.abs(now - ts) > MAX_SKEW_S) return text("clock skew", 400);
  if (typeof payload.raw !== "string") return text("no raw", 400);

  await ensureSchema(env.DB);
  const res = await env.DB.prepare(
    "INSERT INTO reports (host, ts, received_at, raw) VALUES (?1, ?2, ?3, ?4) " +
    "ON CONFLICT(host) DO UPDATE SET ts = excluded.ts, received_at = excluded.received_at, raw = excluded.raw WHERE excluded.ts > reports.ts",
  ).bind(host.name, ts, now, payload.raw).run();
  if (!res.meta.changes) return text("stale", 409);
  return new Response(null, { status: 204 });
}

// ── 提醒邮件（Cron，可选）──────────────────────────────────

const mailConfigured = (env) => !!(env.RESEND_API_KEY && env.ALERT_FROM && env.ALERT_TO);

async function sendMail(env, subject, body) {
  const res = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: { authorization: `Bearer ${env.RESEND_API_KEY}`, "content-type": "application/json" },
    body: JSON.stringify({ from: `baxian fleet <${env.ALERT_FROM}>`, to: [env.ALERT_TO], subject, text: body }),
  });
  if (!res.ok) throw new Error(`Resend HTTP ${res.status}: ${(await res.text()).slice(0, 200)}`);
}

async function runAlerts(env) {
  const db = env.DB;
  if (!mailConfigured(env)) {
    console.log("alert mail not configured (RESEND_API_KEY / ALERT_FROM / ALERT_TO); skipping");
    return;
  }
  const now = Math.floor(Date.now() / 1000);
  const reports = await loadReports(db);
  const statuses = buildStatuses(INVENTORY, reports);
  const crit = buildAlerts(INVENTORY, statuses, now).filter((a) => a.sev === "crit");
  const current = new Map(crit.map((a) => [a.key, a]));

  const { results } = await db.prepare("SELECT key, sev, host, msg, since FROM alert_state").all();
  const known = new Map(results.map((r) => [r.key, r]));
  const initialized = await db.prepare("SELECT v FROM meta WHERE k = 'mail_initialized'").first();

  const opened = crit.filter((a) => !known.has(a.key));
  const closed = results.filter((r) => !current.has(r.key));
  const remainingCount = results.length + opened.length - closed.length;
  const stmts = [];
  for (const a of opened) stmts.push(db.prepare("INSERT INTO alert_state (key, sev, host, msg, since) VALUES (?1, ?2, ?3, ?4, ?5)").bind(a.key, a.sev, a.host, a.msg, now));
  for (const r of closed) stmts.push(db.prepare("DELETE FROM alert_state WHERE key = ?1").bind(r.key));
  if (!initialized) stmts.push(db.prepare("INSERT INTO meta (k, v) VALUES ('mail_initialized', ?1)").bind(String(now)));

  let subject = null, body = null;
  const link = env.DASHBOARD_URL || (INVENTORY.site?.fleet_domain ? `https://${INVENTORY.site.fleet_domain}/` : "");
  if (!initialized) {
    subject = `[fleet] 监控已启用（当前 ${crit.length} 条严重提醒）`;
    body = `baxian fleet 的离线 / 严重提醒邮件已启用。之后每条严重提醒出现和消失时各发一封。\n\n` +
      (crit.length ? `当前的严重提醒：\n${crit.map((a) => `· ${a.host}：${a.msg}`).join("\n")}\n` : "当前没有严重提醒。\n") +
      (link ? `\n${link}\n` : "");
  } else if (opened.length || closed.length) {
    const hosts = [...new Set([...opened.map((a) => a.host), ...closed.map((r) => r.host)])];
    const offline = opened.filter((a) => a.key.endsWith(":offline")).map((a) => a.host);
    subject = offline.length ? `[fleet] 离线：${offline.join("、")}`
      : opened.length ? `[fleet] 严重：${hosts.join("、")}` : `[fleet] 已恢复：${hosts.join("、")}`;
    body = [
      opened.length ? `新的严重提醒：\n${opened.map((a) => `· ${a.host}：${a.msg}`).join("\n")}` : "",
      closed.length ? `已恢复：\n${closed.map((r) => `· ${r.host}：${r.msg}（持续 ${Math.round((now - r.since) / 60)} 分钟）`).join("\n")}` : "",
      remainingCount ? `目前仍有 ${remainingCount} 条严重提醒。` : "目前没有严重提醒。",
      `${fmtTs(now)}（UTC+8）${link ? "\n" + link : ""}`,
    ].filter(Boolean).join("\n\n") + "\n";
  }
  if (subject) await sendMail(env, subject, body);
  if (stmts.length) await db.batch(stmts);
}

// ── 入口 ────────────────────────────────────────────────

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const ingestHost = (env.INGEST_HOST || INVENTORY.site?.fleet_ingest_domain || "").toLowerCase();
    if (ingestHost && url.hostname.toLowerCase() === ingestHost) {
      return url.pathname === "/api/report" ? handleReport(request, env) : text("Not Found", 404);
    }

    if (request.method !== "GET" && request.method !== "HEAD") return text("Method Not Allowed", 405);
    const team = (env.ACCESS_TEAM || "").replace(/\/+$/, "");
    const aud = env.ACCESS_AUD || "";
    const token = request.headers.get("cf-access-jwt-assertion") || "";
    if (!team || !aud || !token) return text("Forbidden", 403);
    let claims = null;
    try {
      claims = await verifyAccessJwt(token, team, aud);
    } catch (err) {
      console.log("access jwt verify error:", String(err));
    }
    if (!claims) return text("Forbidden", 403);

    switch (url.pathname) {
      case "/":
      case "/index.html":
        return respond(indexHtml, 200, "text/html; charset=utf-8");
      case "/fleet.css":
        return respond(css, 200, "text/css; charset=utf-8");
      case "/fleet-core.js":
        return respond(coreJs, 200, "text/javascript; charset=utf-8");
      case "/fleet-ui.js":
        return respond(uiJs, 200, "text/javascript; charset=utf-8");
      case "/api/status":
        return json({ now: Math.floor(Date.now() / 1000), reports: await loadReports(env.DB) });
      default:
        return text("Not Found", 404);
    }
  },

  async scheduled(event, env, ctx) {
    ctx.waitUntil(runAlerts(env));
  },
};
