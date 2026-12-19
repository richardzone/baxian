// fleet 仪表盘浏览器端渲染（零硬编码：域名和告警邮箱从 inventory.site 读取）。

import {
  TB, buildAlerts, buildStatuses, daysUntil, expectedOnline, fmtTs, humanBytes, humanDuration, tenantEgress,
} from "./fleet-core.js";

const STATUS_LABEL = { live: "live", pending: "pending", planned: "待创建", retired: "已下线" };
const PROVIDER_LABEL = { oracle: "Oracle", aliyun: "阿里云", aws: "AWS", azure: "Azure", gcp: "GCP", vultr: "Vultr", do: "DigitalOcean" };
const SEV_LABEL = { crit: "严重", warn: "注意", info: "提示" };
const SYSTEM_PORTS = new Set([22, 53, 68, 111, 323, 546]);

const e = (x) => String(x ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
const pill = (text, cls) => `<span class="pill ${e(cls)}">${e(text)}</span>`;

function humanIb(n) {
  if (n == null) return "—";
  if (n >= 1024 ** 3) return `${(n / 1024 ** 3).toFixed(1)} GiB`;
  if (n >= 1024 ** 2) return `${(n / 1024 ** 2).toFixed(1)} MiB`;
  return `${Math.round(n / 1024)} KiB`;
}

function ratioBar(r, warn = 0.8, crit = 0.95) {
  if (r == null) return '<span class="muted">—</span>';
  const cls = r >= crit ? "crit" : r >= warn ? "warn" : "ok";
  const pct = Math.max(0, Math.min(r, 1)) * 100;
  // 用原生 <progress> 代替内联样式属性，严格兼容 Worker 下发的 CSP style-src 'self'
  return `<progress class="bar ${cls}" value="${pct.toFixed(1)}" max="100" title="${(r * 100).toFixed(1)}%"></progress><span class="pct">${Math.round(r * 100)}%</span>`;
}

function hostRows(inv, st, nowS) {
  const certDays = inv.quotas?.alerts?.cert_days ?? 14;
  return (inv.hosts || []).filter((h) => h.status !== "retired").map((h) => {
    const s = st[h.name] || {};
    const shape = h.shape || {};
    const spec = `${shape.cpu ?? "?"}C / ${shape.ram_gb ?? "?"}G / ${shape.disk_gb ?? "?"}G · ${shape.arch ?? "?"}`;
    let online = s.ok ? pill("在线", "ok") : st[h.name] ? pill("离线", "crit") : pill("未采集", "muted");
    if (h.status === "planned") online = pill("不存在", "muted");
    const age = s.collected_at ? nowS - s.collected_at : null;
    const src = s.source === "push" ? "自报" : s.source === "mac" ? "本地探针" : "";
    const seen = age != null ? `<div class="sub">${e(src)} · ${humanDuration(age)}前</div>` : "";
    const mem = s.mem, disk = s.disk, t = s.traffic || {};
    const memR = mem?.total ? 1 - mem.available / mem.total : null;
    const swap = mem?.swap_total ? `<div class="sub">swap ${humanIb(mem.swap_total - mem.swap_free)} / ${humanIb(mem.swap_total)}</div>` : "";
    const diskR = disk?.total ? disk.used / disk.total : null;
    const la = s.loadavg;
    const load = la ? `${la.map((x) => x.toFixed(2)).join(" ")}<div class="sub">${s.nproc ?? "?"} 核</div>` : "—";
    const units = s.units || {};
    const svc = [];
    if (h.stack === "system-manager" || s.deploy?.profile)
      for (const u of ["sing-box", "baxian-firewall", "baxian-vnstat", "baxian-fleet-report.timer"])
        if (units[u] && !(u.endsWith(".timer") && units[u] === "inactive" && s.source !== "push"))
          svc.push(pill(u.replace(".timer", ""), units[u] === "active" ? "ok" : "crit"));
    const ports = [...new Set((s.listen || []).filter((p) => p.port < 32768 && !SYSTEM_PORTS.has(p.port)).map((p) => `${p.port}/${p.proto.slice(0, 3)}`))];
    const portsHtml = ports.length ? `<div class="sub ports" title="${e(ports.join(" "))}">端口 ${e(ports.slice(0, 10).join(" "))}${ports.length > 10 ? " …" : ""}</div>` : "";
    let certHtml = "—";
    const certShown = (s.certs || []).filter((c) => c.not_after > 0);
    if (certShown.length) {
      const c = certShown[0];
      const days = (c.not_after - nowS) / 86400;
      const cls = days <= 3 ? "crit" : days <= certDays ? "warn" : "ok";
      certHtml = `<span class="${cls}t">${fmtTs(c.not_after).slice(0, 10)}</span><div class="sub">${Math.round(days)} 天</div>`;
    }
    const dep = s.deploy || {};
    let depHtml = "—";
    if (dep.profile || dep.commit) {
      const store = (dep.out || dep.profile || "").split("/").pop().slice(0, 8);
      const tg = dep.target ? `对照 ${dep.target.ref || "?"}（求值于 ${fmtTs(dep.target.evaluated_at)}）` : "";
      const tag = {
        current: pill("最新", "ok"),
        behind: pill("落后", "warn"),
        unknown: pill("未知", "muted"),
      }[dep.state] || "";
      const tagTitle = [tg, dep.why].filter(Boolean).join("；");
      const tagHtml = tag && tagTitle ? `<span title="${e(tagTitle)}">${tag}</span>` : tag;
      const label = dep.commit
        ? `<code title="${e(dep.out || dep.profile || "")}">${e(dep.commit)}</code>`
        : `<code title="${e(dep.profile)}">${e(store)}</code>`;
      const dirty = dep.dirty ? ` ${pill("dirty", "muted")}` : "";
      depHtml = `${label} ${tagHtml}${dirty}<div class="sub">${fmtTs(dep.deployed_at || dep.activated)}</div>`;
    }
    const tx = "tx" in t ? humanBytes(t.tx) : '<span class="muted">无数据</span>';
    const quota = h.egress_unlimited ? '<div class="sub">不限流量</div>' : h.egress_quota_tb ? `<div class="sub">配额 ${e(h.egress_quota_tb)} TB/月</div>` : "";
    return `
<tr class="st-${e(h.status)}">
  <td><div class="name">${e(h.flag || "")} ${e(h.name)}</div><div class="sub">${e(h.domain || "")}</div><div class="sub mono">${e(h.ip || "")}</div></td>
  <td>${pill(STATUS_LABEL[h.status] || h.status, "st-" + h.status)}<div class="sub">${online}</div>${seen}</td>
  <td>${e(PROVIDER_LABEL[h.provider] || h.provider || "—")}<div class="sub">${e(h.account || "")}</div><div class="sub">${e(h.region || "")}</div></td>
  <td>${e(shape.type || "")}<div class="sub">${e(spec)}</div><div class="sub">${e(s.os || h.os || "")}</div></td>
  <td class="nowrap">${load}</td>
  <td>${ratioBar(memR)}<div class="sub">${mem ? humanIb(mem.total - mem.available) + " / " + humanIb(mem.total) : ""}</div>${swap}</td>
  <td>${ratioBar(diskR)}<div class="sub">${disk ? humanIb(disk.avail) + " 可用" : ""}</div></td>
  <td>${tx}<div class="sub">${e(t.month || "")}${t.since ? " · 起 " + e(t.since) : ""}</div>${quota}</td>
  <td class="svc">${svc.join(" ") || '<span class="muted">—</span>'}${portsHtml}<div class="sub">${e((h.protocols || []).join(" · "))}</div>${(h.services || []).length ? `<div class="sub">${e(h.services.join("、"))}</div>` : ""}</td>
  <td>${certHtml}</td>
  <td>${depHtml}</td>
  <td>${s.uptime_s ? humanDuration(s.uptime_s) : "—"}</td>
</tr>`;
  }).join("");
}

function tenantRows(inv, st) {
  const quotaTb = inv.quotas?.oracle_egress_tb_per_tenant ?? 10;
  const accounts = Object.fromEntries((inv.accounts || []).map((a) => [a.id, a]));
  return Object.entries(tenantEgress(inv, st)).sort(([a], [b]) => a.localeCompare(b)).map(([acct, info]) => {
    const a = accounts[acct] || {};
    let detail = info.hosts.map(([n, tx]) => `${e(n)} ${humanBytes(tx)}`).join("、");
    if (info.missing.length) detail += `<span class="muted">（无数据：${e(info.missing.join("、"))}）</span>`;
    return `<tr><td><b>${e(a.name || acct)}</b><div class="sub">${e(a.region || "")}</div></td><td class="wide">${ratioBar(info.tx / (quotaTb * TB))}</td><td>${humanBytes(info.tx)} / ${quotaTb} TB</td><td class="sub">${detail}</td></tr>`;
  }).join("");
}

function subsSection(inv) {
  const subs = inv.subs || {};
  const hosts = Object.fromEntries((inv.hosts || []).map((h) => [h.name, h]));
  const items = Object.entries(subs).map(([n, st]) => {
    const h = hosts[n] || {};
    return `<li>${pill(st, "st-" + st)} <b>${e(h.flag || "")} ${e(n)}</b> <span class="muted">${e((h.protocols || []).join(" · "))}</span></li>`;
  }).join("");
  const live = Object.values(subs).filter((s) => s === "live").length;
  const subLabel = inv.site?.sub_domain ? `（${e(inv.site.sub_domain)}）` : "";
  return `<p class="muted">订阅${subLabel}只包含 fleet.yaml 里 <code>status: live</code> 的节点，当前 ${live} 个。</p><ul class="subs">${items || '<li class="muted">暂无节点</li>'}</ul>`;
}

function renewalRows(inv, nowS) {
  const entries = (inv.domains || []).map((d) => [d.name, "域名", d.expires, `${d.registrar || ""} · DNS ${d.dns || ""}${d.auto_renew ? "" : " · 未开自动续费"}`, d.note]);
  for (const h of inv.hosts || []) if (h.cost?.renews && h.status !== "retired") entries.push([h.name, "续费", h.cost.renews, h.cost.plan || "", h.note]);
  return entries.sort((a, b) => String(a[2]).localeCompare(String(b[2]))).map(([name, kind, exp, info, note]) => {
    const days = daysUntil(exp, nowS);
    const cls = days != null && days <= 14 ? "crit" : days != null && days <= 60 ? "warn" : "";
    return `<tr><td><b>${e(name)}</b></td><td>${e(kind)}</td><td class="${cls}t">${e(exp)}</td><td>${days == null ? "" : days + " 天"}</td><td class="sub">${e(info)}</td><td class="sub">${e(note || "")}</td></tr>`;
  }).join("");
}

function costLine(inv) {
  let total = 0;
  const unknown = [];
  for (const h of inv.hosts || []) {
    if (h.status === "retired") continue;
    if (h.cost?.monthly_usd == null) unknown.push(h.name);
    else total += h.cost.monthly_usd;
  }
  return `在用机器月费合计 <b>$${total.toFixed(2)}</b>${unknown.length ? `（未填金额：${e(unknown.join("、"))}）` : ""}`;
}

function accountRows(inv) {
  const hosts = inv.hosts || [];
  return (inv.accounts || []).map((a) => {
    const mine = hosts.filter((h) => h.account === a.id && h.status !== "retired").map((h) => h.name);
    const retired = a.status === "retired";
    return `<tr class="${retired ? "retired" : ""}"><td><b>${e(a.name)}</b></td><td>${e(PROVIDER_LABEL[a.provider] || a.provider)}</td><td>${e(a.login || "")}</td><td>${e(a.region || "")}</td><td>${e(mine.join("、")) || "—"}</td><td>${pill(retired ? "已停用" : "在用", retired ? "muted" : "ok")}</td><td class="sub">${e(a.note || "")}</td></tr>`;
  }).join("");
}

function retiredList(inv) {
  return (inv.hosts || []).filter((h) => h.status === "retired").map((h) => {
    const meta = [PROVIDER_LABEL[h.provider] || h.provider, h.region, h.retired ? `下线 ${h.retired}` : null].filter(Boolean).join(" · ")
      + (h.cost?.monthly_usd ? ` · 原月费 $${h.cost.monthly_usd}` : "");
    return `<li><b>${e(h.flag || "")} ${e(h.name)}</b> <span class="muted">${e(meta)}</span>${h.note ? `<div class="sub">${e(h.note)}</div>` : ""}</li>`;
  }).join("");
}

function offlineNote(inv) {
  const warn = inv.quotas?.alerts?.offline_warn_minutes ?? 15;
  const crit = inv.quotas?.alerts?.offline_crit_minutes ?? 30;
  return warn < crit
    ? `超过 ${warn} 分钟没上报只在页面提示「上报延迟」，超过 ${crit} 分钟才算离线、发邮件。`
    : `超过 ${crit} 分钟没上报算离线、发邮件。`;
}

export function renderMain(inv, reports, nowS, meta = {}) {
  const st = buildStatuses(inv, reports);
  const alerts = buildAlerts(inv, st, nowS);
  const active = (inv.hosts || []).filter((h) => h.status !== "retired");
  const expected = active.filter(expectedOnline);
  const online = expected.filter((h) => {
    const s = st[h.name];
    return s?.ok && !alerts.some((a) => a.key === `${h.name}:offline`);
  }).length;
  const totalTx = active.reduce((n, h) => n + (st[h.name]?.traffic?.tx || 0), 0);
  const count = (k) => active.filter((h) => h.status === k).length;
  const ncrit = alerts.filter((a) => a.sev === "crit").length;
  const nwarn = alerts.filter((a) => a.sev === "warn").length;
  const latest = Math.max(0, ...Object.values(st).map((s) => s.collected_at || 0));

  let banner = "";
  if (meta.fetchError) banner = `<div class="stale">刷新失败：${e(meta.fetchError)}（显示的是上一次拿到的数据）</div>`;
  else if (!latest) banner = '<div class="stale">没有采集数据 —— 下面的实时状态全部为空。</div>';
  else if (nowS - latest > 3600) banner = `<div class="stale">数据已过期：最新一条是 ${fmtTs(latest)}（${humanDuration(nowS - latest)}前）</div>`;

  const alertsHtml = alerts.map((a) => `<li><span class="sev ${a.sev}">${SEV_LABEL[a.sev]}</span><span class="h">${e(a.host)}</span><span>${e(a.msg)}</span></li>`).join("") || '<li class="muted">没有提醒</li>';
  const nRetired = (inv.hosts || []).filter((h) => h.status === "retired").length;
  const alertTo = inv.site?.alert_to ? `到 ${e(inv.site.alert_to)}` : "（未配置告警邮箱）";
  const tRows = tenantRows(inv, st);

  return `
<header><h1>baxian fleet</h1>
<span class="muted">最新数据 ${fmtTs(latest)} · 页面 ${fmtTs(nowS)}${meta.live ? " · 每分钟自动刷新" : " · 本地快照"} · fleet.yaml ${e(inv.updated || "?")}（发布 ${fmtTs(inv.published_at)}）· UTC+8</span></header>
${banner}
<div class="tiles">
  <div class="card tile"><div class="v">${online} / ${expected.length}</div><div class="k">在线 / 应在线</div></div>
  <div class="card tile"><div class="v">${count("live")}</div><div class="k">live（已上线）</div></div>
  <div class="card tile"><div class="v">${count("pending") + count("planned")}</div><div class="k">pending / 待创建</div></div>
  <div class="card tile"><div class="v">${humanBytes(totalTx)}</div><div class="k">本月总出站</div></div>
  <div class="card tile"><div class="v"><span class="critt">${ncrit}</span> · <span class="warnt">${nwarn}</span></div><div class="k">严重 · 注意</div></div>
</div>

<h2>提醒</h2>
<div class="card"><ul class="alerts">${alertsHtml}</ul>
<p class="sub">严重提醒会发邮件${alertTo}，恢复时再发一封。${offlineNote(inv)}</p></div>

<h2>机器</h2>
<div class="card"><table class="cards">
<thead><tr><th>主机</th><th>状态</th><th>云 / 账号</th><th>规格</th><th>负载</th><th>内存</th><th>磁盘 /</th><th>本月出站</th><th>服务</th><th>证书到期</th><th>部署版本</th><th>开机</th></tr></thead>
<tbody>${hostRows(inv, st, nowS) || '<tr><td colspan="12" class="muted">暂无节点（运行 ./scripts/add-host.sh 接入）</td></tr>'}</tbody></table></div>

${tRows ? `<h2>Oracle 租户出站流量</h2>
<div class="card"><table class="tenants"><tbody>${tRows}</tbody></table>
<p class="sub">每租户每月 ${inv.quotas?.oracle_egress_tb_per_tenant ?? 10} TB。数据来自各机 vnstat。</p></div>` : ""}

<h2>订阅节点</h2>
<div class="card">${subsSection(inv)}</div>

<h2>到期与续费</h2>
<div class="card"><table class="cards"><thead><tr><th>名称</th><th>类型</th><th>到期</th><th>剩余</th><th>说明</th><th>备注</th></tr></thead>
<tbody>${renewalRows(inv, nowS) || '<tr><td colspan="6" class="muted">暂无记录</td></tr>'}</tbody></table>
<p class="sub">${costLine(inv)}</p></div>

${(inv.accounts || []).length ? `<h2>云账号</h2>
<div class="card"><table class="cards"><thead><tr><th>账号</th><th>云</th><th>登录</th><th>地域</th><th>机器</th><th>状态</th><th>备注</th></tr></thead>
<tbody>${accountRows(inv)}</tbody></table></div>` : ""}

${nRetired ? `<details${meta.retiredOpen ? " open" : ""}><summary>已下线的机器（${nRetired}）</summary>
<div class="card"><ul class="retired">${retiredList(inv)}</ul></div></details>` : ""}

<footer>静态清单见 fleet.yaml；实时数据由各机 baxian-fleet-report 每 5 分钟签名上报（或本地 scripts/fleet-status.sh 探针快照）。</footer>`;
}

function labelCells(root) {
  for (const t of root.querySelectorAll("table.cards")) {
    const heads = [...t.querySelectorAll("thead th")].map((x) => x.textContent);
    for (const r of t.tBodies[0].rows) [...r.cells].forEach((c, i) => (c.dataset.l = heads[i] || ""));
  }
}

export function boot() {
  const main = document.querySelector("main");
  const inv = JSON.parse(document.getElementById("inventory").textContent);
  const embedded = document.getElementById("reports");
  let reports = {};
  const draw = (meta) => {
    const open = main.querySelector("details")?.open;
    main.innerHTML = renderMain(inv, reports, Math.floor(Date.now() / 1000), { ...meta, retiredOpen: open });
    labelCells(main);
  };
  if (embedded) {
    reports = JSON.parse(embedded.textContent);
    draw({ live: false });
    return;
  }
  const refresh = async () => {
    try {
      const r = await fetch("/api/status", { cache: "no-store", credentials: "same-origin" });
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      reports = (await r.json()).reports || {};
      draw({ live: true });
    } catch (err) {
      draw({ live: true, fetchError: String(err.message || err) });
    }
  };
  refresh();
  setInterval(refresh, 60_000);
}

if (typeof document !== "undefined" && document.getElementById("inventory")) boot();
