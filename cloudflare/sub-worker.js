// baxian 订阅分发 Worker（可选扩展，部署在 site.sub_domain，例如 sub.example.com）
//
//   https://<sub_domain>/<TOKEN>/singbox   sing-box / SFI / SFA / Karing
//   https://<sub_domain>/<TOKEN>/clash     Clash Meta（mihomo）/ Clash Verge / FlClash
//   https://<sub_domain>/<TOKEN>/uris      base64 分享链接（Karing / Shadowrocket / v2rayN）
//
// 订阅内容和 TOKEN 都是 Worker 的 secret 绑定（加密存放），本文件不含任何凭据。
// 单个 secret 绑定上限约 5 kB，所以每种订阅存成 gzip + base64 并按 4000 字符切段：
// SUB_SINGBOX_0、SUB_SINGBOX_1 ……，这里按序拼接、解码、解压。
// TOKEN 未配置或短于 MIN_TOKEN 位时一律返回 404（fail closed）。
// 由 scripts/publish-subscriptions.sh 生成内容并上传。

const KINDS = {
  singbox: { env: "SUB_SINGBOX", type: "application/json; charset=utf-8", file: "baxian.json" },
  clash:   { env: "SUB_CLASH",   type: "text/yaml; charset=utf-8",        file: "baxian.yaml" },
  uris:    { env: "SUB_URIS",    type: "text/plain; charset=utf-8",       file: "baxian.txt" },
};

const MIN_TOKEN = 32;

function timingSafeEqual(a, b) {
  if (typeof a !== "string" || typeof b !== "string" || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

// 拼接 <name>_0、<name>_1 …… → base64 解码 → gunzip。没有分段则返回 null
async function load(env, name) {
  const parts = [];
  for (let i = 0; env[`${name}_${i}`] !== undefined; i++) parts.push(env[`${name}_${i}`]);
  if (parts.length === 0) return null;
  const bytes = Uint8Array.from(atob(parts.join("")), (c) => c.charCodeAt(0));
  const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"));
  return await new Response(stream).text();
}

export default {
  async fetch(request, env) {
    const notFound = () => new Response("Not Found", { status: 404 });
    if (request.method !== "GET" && request.method !== "HEAD") return notFound();

    const segments = new URL(request.url).pathname.split("/");
    if (segments.length !== 3) return notFound();
    const [, token, kind] = segments;
    if (typeof env.TOKEN !== "string" || env.TOKEN.length < MIN_TOKEN) return notFound();
    if (!timingSafeEqual(token || "", env.TOKEN)) return notFound();
    const k = KINDS[kind];
    if (!k) return notFound();
    const body = await load(env, k.env);
    if (body === null) return notFound();

    return new Response(request.method === "HEAD" ? null : body, {
      headers: {
        "content-type": k.type,
        "content-disposition": `attachment; filename*=UTF-8''${encodeURIComponent(k.file)}`,
        "profile-update-interval": "24",
        "cache-control": "no-store",
        "x-robots-tag": "noindex",
      },
    });
  },
};
