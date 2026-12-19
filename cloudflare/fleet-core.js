// fleet 仪表盘的共享逻辑：解析探针输出、计算提醒。
//
// 同一份纯 JS 代码跑在两处：
//   · Worker（cloudflare/fleet-worker.js）：Cron 每 5 分钟算一次提醒
//   · 浏览器（cloudflare/fleet-ui.js）：渲染页面

export const TB = 1000 ** 4;
export const GB = 1000 ** 3;
export const REPORT_INTERVAL_S = 300;
export const offlineWarnS = (cfg) => (cfg.offline_warn_minutes ?? 15) * 60 + 60;
export const offlineCritS = (cfg) => (cfg.offline_crit_minutes ?? 30) * 60 + 60;

const SEV_ORDER = { crit: 0, warn: 1, info: 2 };

// ── 解析 ────────────────────────────────────────────────

function parseVnstat(js, nowS) {
  let data;
  try {
    data = JSON.parse(js);
  } catch {
    return { error: "vnstat 没有数据：" + (js.trim().slice(0, 120) || "输出为空") };
  }
  const i = (data.interfaces || [])[0];
  if (!i) return { error: "vnstat 没有这个网卡的数据" };
  const months = (i.traffic || {}).month || [];
  const d = new Date(nowS * 1000);
  const y = d.getUTCFullYear(), m = d.getUTCMonth() + 1;
  const cur = months.find((x) => x.date.year === y && x.date.month === m);
  const c = (i.created || {}).date || {};
  const pad = (n) => String(n ?? 0).padStart(2, "0");
  return {
    interface: i.name,
    month: `${y}-${pad(m)}`,
    tx: cur ? cur.tx : null,
    rx: cur ? cur.rx : null,
    since: `${c.year ?? "?"}-${pad(c.month)}-${pad(c.day)}`,
    history: months.slice(-6).map((x) => ({ month: `${x.date.year}-${pad(x.date.month)}`, tx: x.tx, rx: x.rx })),
  };
}

export function parseProbe(raw, receivedAt) {
  const d = { collected_at: receivedAt, ok: false };
  const mem = {}, units = {}, listen = new Map(), certs = new Map();
  for (const line of (raw || "").split("\n")) {
    if (!line.startsWith("@")) continue;
    const sp = line.indexOf(" ");
    const key = sp < 0 ? line.slice(1) : line.slice(1, sp);
    const val = sp < 0 ? "" : line.slice(sp + 1);
    switch (key) {
      case "now": d.remote_time = parseInt(val, 10); break;
      case "hostname": case "os": case "kernel": case "arch": case "iface": case "vnstat_src": case "egress": d[key] = val; break;
      case "nproc": d.nproc = parseInt(val, 10); break;
      case "loadavg": d.loadavg = val.split(/\s+/).map(Number); break;
      case "uptime": d.uptime_s = Math.floor(parseFloat(val)); break;
      case "mem": { const [k, v] = val.split(/\s+/); mem[k] = parseInt(v, 10) * 1024; break; }
      case "disk": { const [t, u, a] = val.split(/\s+/).map((x) => parseInt(x, 10) * 1024); d.disk = { total: t, used: u, avail: a }; break; }
      case "vnstat_json": d.traffic = parseVnstat(val, receivedAt); break;
      case "unit": { const [u, st] = val.split(" "); units[u] = st || "unknown"; break; }
      case "listen": { const [p, port] = val.split(" "); if (/^\d+$/.test(port || "")) listen.set(`${p}/${port}`, { proto: p, port: +port }); break; }
      case "cert": { const s = val.indexOf(" "); certs.set(val.slice(s + 1), { not_after: parseInt(val.slice(0, s), 10), path: val.slice(s + 1) }); break; }
      case "sm_profile": if (val) (d.deploy ??= {}).profile = val; break;
      case "sm_activated": if (val) (d.deploy ??= {}).activated = parseInt(val, 10); break;
      case "deployed_commit": if (val) (d.deploy ??= {}).commit = val; break;
      case "deployed_dirty": (d.deploy ??= {}).dirty = val === "1"; break;
      case "deployed_time": if (val) (d.deploy ??= {}).deployed_at = Math.floor(Date.parse(val) / 1000) || undefined; break;
      case "deployed_out": if (val) (d.deploy ??= {}).out = val; break;
      case "end": d.ok = true; break;
    }
  }
  if (Object.keys(mem).length)
    d.mem = { total: mem.MemTotal || 0, available: mem.MemAvailable || 0, swap_total: mem.SwapTotal || 0, swap_free: mem.SwapFree || 0 };
  if (Object.keys(units).length) d.units = units;
  if (listen.size) d.listen = [...listen.values()].sort((a, b) => a.port - b.port || a.proto.localeCompare(b.proto));
  if (certs.size) d.certs = [...certs.values()].sort((a, b) => a.not_after - b.not_after);
  if (!d.ok) d.error = "探针没有跑完（输出被截断）";
  return d;
}

export function buildStatuses(inventory, reports) {
  const out = {};
  for (const [name, r] of Object.entries(reports || {})) {
    if (!r.raw && !r.error) {
      if (r.rejected) out[name] = { ok: false, collected_at: 0, error: "从没收到过有效上报", rejected: r.rejected };
      continue;
    }
    let s;
    if (r.error && !r.raw) s = { ok: false, collected_at: r.received_at, error: r.error };
    else s = parseProbe(r.raw, r.received_at);
    s.source = r.source;
    if (r.rejected) s.rejected = r.rejected;
    const dep = s.deploy;
    if (dep && dep.out) {
      const tg = inventory.targets || {};
      const want = (tg.targets || {})[name];
      if (want) {
        dep.target = { out: want, ref: tg.ref, evaluated_at: tg.evaluated_at };
        if (dep.out === want) dep.state = "current";
        else if (dep.deployed_at && tg.evaluated_at && dep.deployed_at > tg.evaluated_at) {
          dep.state = "unknown"; dep.why = "部署晚于这次求值（比快照新），重新发布仪表盘后才知道";
        } else dep.state = "behind";
      } else { dep.state = "unknown"; dep.why = "发布仪表盘时没有求值结果"; }
      dep.behind = dep.state === "behind";
    }
    out[name] = s;
  }
  return out;
}

// ── 判断 ────────────────────────────────────────────────

export function expectedOnline(h) {
  return !["retired", "planned"].includes(h.status) && !!h.ssh;
}

export function observedStack(h, s) {
  if (!s || !s.ok) return h.stack || "";
  if (s.deploy?.profile && s.units?.["sing-box"] === "active") return "system-manager";
  return h.stack || "";
}

export function tenantEgress(inventory, statuses) {
  const out = {};
  for (const h of inventory.hosts || []) {
    if (h.provider !== "oracle" || ["retired", "planned"].includes(h.status)) continue;
    const acct = h.account || "?";
    const info = (out[acct] ??= { tx: 0, hosts: [], missing: [] });
    const t = statuses[h.name]?.traffic || {};
    if (t.tx != null && !t.error) {
      info.tx += t.tx;
      info.hosts.push([h.name, t.tx]);
    } else info.missing.push(h.name);
  }
  return out;
}

export function humanBytes(n) {
  if (n == null) return "—";
  for (const [u, s] of [["TB", TB], ["GB", GB], ["MB", 1e6], ["KB", 1e3]]) if (n >= s) return `${(n / s).toFixed(1)} ${u}`;
  return `${Math.floor(n)} B`;
}

export function humanDuration(s) {
  s = Math.floor(s);
  if (s < 3600) return `${Math.max(0, Math.floor(s / 60))} 分钟`;
  if (s < 86400) return `${Math.floor(s / 3600)} 小时`;
  return `${Math.floor(s / 86400)} 天`;
}

export function fmtTs(ts) {
  const n = Number(ts);
  if (!Number.isFinite(n) || n <= 0) return "—";
  const d = new Date((n + 8 * 3600) * 1000);
  if (Number.isNaN(d.getTime())) return "—";
  return d.toISOString().slice(0, 16).replace("T", " ");
}

function parseDate(s) {
  if (!s || !/^\d{4}-\d{2}-\d{2}$/.test(String(s))) return null;
  return Date.parse(`${s}T00:00:00Z`) / 1000;
}

export function daysUntil(dateStr, nowS) {
  const t = parseDate(dateStr);
  return t == null ? null : Math.floor((t - nowS) / 86400);
}

// ── 提醒规则 ────────────────────────────────────────────

export function buildAlerts(inventory, statuses, nowS) {
  const cfg = inventory.quotas?.alerts || {};
  const certDays = cfg.cert_days ?? 14;
  const renewalDays = cfg.renewal_days ?? 60;
  const egressRatio = cfg.egress_ratio ?? 0.8;
  const diskRatio = cfg.disk_ratio ?? 0.9;
  const memRatio = cfg.mem_ratio ?? 0.9;
  const alerts = [];
  const add = (sev, host, rule, msg) => alerts.push({ sev, host, key: `${host}:${rule}`, msg });

  for (const h of inventory.hosts || []) {
    const name = h.name;
    if (h.status === "retired") continue;
    const rd = daysUntil(h.cost?.renews, nowS);
    if (rd != null && rd <= renewalDays) add(rd <= 14 ? "crit" : "warn", name, "renewal", `续费日 ${h.cost.renews}（还剩 ${rd} 天）`);
    if (h.status === "planned") {
      add("info", name, "planned", h.note || "待创建");
      continue;
    }
    if (!expectedOnline(h)) continue;
    const s = statuses[name];
    if (!s) {
      add("crit", name, "offline", "从没收到过这台机器的数据");
      continue;
    }
    const age = nowS - (s.collected_at || 0);
    const limit = s.source === "push" ? offlineCritS(cfg) : (cfg.stale_hours ?? 24) * 3600;
    const rj = s.rejected;
    if (rj && nowS - rj.at < 1800 && !(s.source === "push" && s.collected_at > rj.at))
      add("warn", name, "rejected", `上报被拒：收到声称来自该节点、但未通过验签的请求（${fmtTs(rj.at)}；${rj.reason}）。这不代表节点故障；若确认机器重装过，请核对 /etc/ssh/ssh_host_ed25519_key.pub 与 fleet.yaml 的 host_key`);
    if (!s.ok) {
      add("crit", name, "offline", `连不上：${s.error || "未知错误"}`);
      continue;
    }
    if (age > limit) {
      if (s.source === "push") add("crit", name, "offline", `${humanDuration(age)}没有上报（最后一次 ${fmtTs(s.collected_at)}）`);
      else add("warn", name, "stale", `数据已过期：本地探针最后采集于 ${fmtTs(s.collected_at)}（${humanDuration(age)}前），这台还没开始自己上报`);
    } else if (s.source === "push" && age > offlineWarnS(cfg)) {
      add("warn", name, "late", `上报延迟：${humanDuration(age)}没有新数据（超过 ${Math.round(offlineCritS(cfg) / 60)} 分钟算离线并发邮件）`);
    }
    if (s.source !== "push" && observedStack(h, s) === "system-manager")
      add("info", name, "no-push", "还没开始自己上报，数据来自本地 SSH 探针");

    const units = s.units || {};
    if (s.vnstat_src === "baxian" && units["baxian-vnstat"] && units["baxian-vnstat"] !== "active")
      add("warn", name, "unit-baxian-vnstat", `baxian-vnstat 不是 active（${units["baxian-vnstat"]}），本月流量统计和配额提醒不可靠`);
    const stack = observedStack(h, s);
    if (stack !== h.stack) add("warn", name, "stack-drift", `机器上实际是 ${stack} 栈，fleet.yaml 写的是 ${h.stack}`);
    if (stack === "system-manager") {
      for (const u of ["sing-box", "baxian-firewall"])
        if (units[u] !== "active") add("crit", name, `unit-${u}`, `${u} 不是 active（${units[u] || "未知"}）`);
      const eg = s.egress;
      if (eg && !["ok", "off", "inactive"].includes(eg)) {
        const why = {
          missing: "出站限制表 inet baxian-egress 没加载",
          "uid-mismatch": "出站限制表里的 UID 和 sing-box 现在的 UID 不一致",
          unknown: "读不了出站限制表的状态",
        }[eg] || `出站限制表状态异常（${eg}）`;
        add("warn", name, "egress-guard", `${why}：少了拦截 sing-box 发往内网的那一层（路由层仍拦 TCP 和 UDP 会话首包）。请查看 journalctl -u sing-box 里 baxian-egress-guard 的日志`);
      }
      const dep = s.deploy || {};
      if (dep.state === "behind") {
        const t = dep.target;
        add("warn", name, "behind", `部署落后于默认分支：机器上的版本和 ${t.ref || "?"} 的求值结果不同（求值于 ${fmtTs(t.evaluated_at)}；机器上记的 commit ${dep.commit || "?"}）`);
      }
    }
    for (const c of s.certs || []) {
      const days = (c.not_after - nowS) / 86400;
      const file = c.path.split("/").pop();
      if (c.not_after <= 0) add("warn", name, `cert-unreadable:${file}`, `读不出证书到期时间：${c.path}`);
      else if (days < 0) add("crit", name, `cert:${file}`, `证书已过期 ${Math.round(-days)} 天（${fmtTs(c.not_after)}）：${file}`);
      else if (days <= certDays) add(days <= 3 ? "crit" : "warn", name, `cert:${file}`, `证书 ${humanDuration(c.not_after - nowS)}后到期（${fmtTs(c.not_after)}）`);
    }
    const hy2Cert = (s.certs || []).some((c) => !h.domain || c.path.endsWith(`/${h.domain}.crt`));
    if (!hy2Cert && (h.protocols || []).includes("Hysteria2")) add("warn", name, "cert-missing", "没找到 Hysteria2 证书文件");
    const disk = s.disk;
    if (disk?.total && disk.used / disk.total >= diskRatio) add("warn", name, "disk", `根分区已用 ${Math.round((disk.used / disk.total) * 100)}%`);
    const mem = s.mem;
    if (mem?.total && 1 - mem.available / mem.total >= memRatio) add("warn", name, "mem", `内存已用 ${Math.round((1 - mem.available / mem.total) * 100)}%`);
    const la = s.loadavg;
    if (la && s.nproc && la[1] >= s.nproc * 1.5) add("warn", name, "load", `5 分钟负载 ${la[1]} 超过 ${s.nproc} 核的 1.5 倍`);
    const t = s.traffic || {};
    if (t.error) add("info", name, "no-traffic", `没有本月流量：${t.error.slice(0, 80)}`);
    else if (s.traffic && t.tx == null)
      add("info", name, "no-traffic", `vnstat 还没有本月（${t.month}，UTC）的记录，这台不计入租户合计`);
    const q = h.egress_quota_tb;
    if (q && t.tx != null && t.tx / (q * TB) >= egressRatio)
      add("warn", name, "egress", `本月出站 ${humanBytes(t.tx)}，已到配额 ${q} TB 的 ${Math.round((t.tx / (q * TB)) * 100)}%`);
  }

  const quotaTb = inventory.quotas?.oracle_egress_tb_per_tenant ?? 10;
  for (const [acct, info] of Object.entries(tenantEgress(inventory, statuses))) {
    const r = info.tx / (quotaTb * TB);
    if (r >= egressRatio) add(r >= 0.95 ? "crit" : "warn", acct, "egress", `租户本月出站 ${humanBytes(info.tx)}，占 ${quotaTb} TB 配额的 ${Math.round(r * 100)}%`);
  }

  for (const d of inventory.domains || []) {
    const days = daysUntil(d.expires, nowS);
    if (days != null && days <= renewalDays) add(days <= 14 ? "crit" : "warn", d.name, "domain", `域名 ${d.expires} 到期（还剩 ${days} 天）`);
  }

  const subs = inventory.subs || {};
  for (const h of inventory.hosts || []) {
    if (h.stack === "system-manager" && h.status === "live" && !(h.name in subs))
      add("warn", h.name, "no-hosts-sm", "fleet.yaml 里是 live，但没有 hosts-sm/" + h.name + ".nix，不会进订阅");
  }

  alerts.sort((a, b) => SEV_ORDER[a.sev] - SEV_ORDER[b.sev] || a.host.localeCompare(b.host));
  return alerts;
}
