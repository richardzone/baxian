# 客户端安装与导入指南

服务器搭好并测通后，本地已经为你生成了现成的配置文件。照着下面步骤装好软件、导进去、打开开关就能上网。

> **省心提示**：`clash.yaml` 和 `sing-box.json` 都已经内置了**国内网站自动直连**规则——微信、淘宝、支付宝、国内视频等自动走本地网络不绕路，海外网站自动走代理；用 `links.txt` 导入 Shadowrocket（小火箭）时，保持默认的「配置 / Config」模式也能实现同样分流。

---

## 1. 先分清 2 种用法（新手直接用方式 1）

### 方式 1：直接导入本地文件（默认，搭好就能用，不需要 Cloudflare）

部署完成后，你电脑本地的 `build/<你的名字>/` 文件夹里会生成 3 个常用文件，按你的设备挑一个导入就行：

| 文件 | 最适合谁 | 一句话说明 |
|---|---|---|
| `links.txt` | **iPhone / iPad（Shadowrocket）** 等 | 最省事：里面是单条节点链接，复制粘贴或转二维码一扫就能用 |
| `clash.yaml` | **Mac / Windows / Android（Clash Verge Rev / FlClash）** | 电脑和安卓最方便：直接导入本地文件，自带国内直连分流 |
| `sing-box.json` | **全平台（Karing / 官方 sing-box >= 1.12）** | 全平台通用：手机、电脑都能用，同样自带国内直连分流 |

> 同目录还会有一个 `uris.txt`（不含 `#` 注释行的纯链接列表），既用于 Cloudflare 订阅上传，也方便 Shadowrocket 有多条节点时一键全选复制。

### 方式 2：Cloudflare 自动更新订阅链接（可选，需托管在 Cloudflare 的域名）

以后如果你**加了新服务器、换了端口、或者从纯 IP 升级成双协议**，不想再把文件传一遍手机，可以直接跟 AI 说：

> 「帮我配个 Cloudflare 自动订阅链接」（或运行 `/baxian-cloudflare`）

配好之后，在你自己的电脑终端运行 `./scripts/publish-subscriptions.sh --links`，会得到 3 条对应格式的专属 HTTPS 订阅链接：
- `.../clash` → 粘贴进 **Clash Verge Rev / FlClash**
- `.../singbox` → 粘贴进 **Karing / 官方 sing-box（iOS / Android）**
- `.../uris` → 粘贴进 **Shadowrocket（小火箭）**

以后每次更新节点，在手机或电脑软件里点一下「更新订阅」就能自动同步（详见 [可选 Cloudflare 订阅与监控](cloudflare-extensions.md)）。

> 说明：Cloudflare 自动订阅默认只给主用户发布；如果用 `/baxian-users` 给亲友开了独立账号，直接把他们的 `build/<亲友名字>/` 文件发过去导入即可。

---

## 2. 手机装什么软件 & 怎么导入？

### iPhone / iPad

#### 首选：Shadowrocket（俗称「小火箭」，App Store 付费购买）

> 需使用**非中国大陆区 Apple ID** 登录 App Store 下载。

- **方式 1（本地导入，默认）**：
  1. 把 `build/<你的名字>/links.txt` 传到手机（传输方式见第 4 节），**只复制以 `vless://` 或 `hysteria2://` 开头的链接行**（不要把 `#` 开头的注释行一起选进去；如果有多条节点想一键全选复制，直接打开同目录的 `uris.txt` 全选复制即可），或者在电脑上把单条链接生成二维码；
  2. 打开 Shadowrocket，通常会自动弹窗提示「允许粘贴 → 添加」，点确认即可完成导入（如果没弹窗，去 iPhone「设置 → Shadowrocket → 从其他 App 粘贴」设为允许，或直接点小火箭左上角扫描二维码 / 从相册选二维码图片导入）；
  3. 保持「全局路由」为默认的 **配置（Config）**，点中刚导入的节点，打开顶部总开关（首次会提示允许添加 VPN 配置，点「允许」并验证面容/密码）。
- **方式 2（订阅链接，可选）**：
  1. 打开 Shadowrocket，点右上角 `+` → **类型**选择 **`Subscribe`（订阅）**；
  2. 在 `URL` 一栏粘贴你的 `.../uris` 订阅链接，备注随便填一个名字，点右上角「完成」；
  3. 列表自动拉出节点后，选中节点并打开顶部开关即可。

#### 免费替代：Karing 或官方 sing-box（iOS 版）

> 同样需要**非中国大陆区 Apple ID** 登录 App Store 免费下载。

- **Karing**（App Store 搜 `Karing`）：
  - 方式 1：把 `sing-box.json` 传到手机 → 打开 Karing → 添加配置 / 导入本地文件选中 `sing-box.json` → 回到首页打开连接开关；
  - 方式 2：在添加配置页粘贴你的 `.../singbox` 订阅链接 → 选中后打开开关。
- **官方 sing-box（iOS 版，版本需 `>= 1.12`）**：在 [sing-box 官方 Apple 客户端页](https://sing-box.sagernet.org/clients/apple/) 点 App Store 链接直接跳转下载（避免搜到山寨软件）：
  - 方式 1：把 `sing-box.json` 传到手机 → 打开 sing-box → 底部 **Profiles** → 点 `+`（新建配置）→ **Type** 选 **Local** 并导入 `sing-box.json` → 回到 **Dashboard** 打开 **Enable**；
  - 方式 2：在 **Profiles** 点 `+` → **Type** 选 **Remote**，填入 `.../singbox` 订阅 URL → 回到 **Dashboard** 打开 **Enable**。

---

### Android

> 以下软件均开源免费，请直接从对应**官方 GitHub Releases（发布页）**下载 APK 安装，避免在搜索引擎下载第三方打包版。

#### 推荐 1：FlClash（导入 `clash.yaml`）

1. 打开 [FlClash 官方 GitHub Releases](https://github.com/concord-net/FlClash/releases)，下载并安装 Android APK（普通手机选 `arm64-v8a`）；
2. 底部点 **配置（Profiles）** → 点右下角 `+`：
   - **方式 1（本地文件）**：选择「文件 / 导入本地文件」，选中传到手机的 `clash.yaml`；
   - **方式 2（订阅链接）**：选择「URL / 通过 URL 导入」，粘贴你的 `.../clash` 订阅链接；
3. 点击刚导入的配置使其处于选中状态；
4. 切回首页，点大号**启动开关**（首次会提示授权 VPN 连接，点「确定」）。

#### 推荐 2：Karing 或官方 sing-box（Android 版，导入 `sing-box.json`）

- **Karing**（[Karing 官方 GitHub Releases](https://github.com/KaringX/karing/releases)）：在「配置 / Profiles」里导入本地 `sing-box.json`（或粘贴 `.../singbox` 订阅 URL）→ 选中配置 → 首页点启动开关。
- **官方 sing-box（Android 版，版本需 `>= 1.12`）**（[sing-box 官方 Android 客户端页](https://sing-box.sagernet.org/clients/android/) 或 [GitHub Releases](https://github.com/SagerNet/sing-box/releases)）：打开 **Profiles** → 点 `+` → 导入本地文件选 `sing-box.json`（或选 **Remote** 填入 `.../singbox` URL）→ 切回 **Dashboard** 点连接开关。

---

## 3. 电脑装什么软件 & 怎么导入？

### macOS / Windows

#### 首选：Clash Verge Rev 或 FlClash（开源免费，推荐新手）

1. 到官方 GitHub Releases 下载对应安装包（Mac 苹果芯片选 `aarch64` / `arm64`，Intel 芯片选 `x64` / `amd64`；Windows 选 `x64` / `amd64` 安装包）：
   - [Clash Verge Rev 官方 GitHub Releases](https://github.com/clash-verge-rev/clash-verge-rev/releases)
   - [FlClash 官方 GitHub Releases](https://github.com/concord-net/FlClash/releases)
2. **导入配置**：
   - **Clash Verge Rev**：打开左侧 **配置 / 订阅（Profiles）** → 方式 1 直接把 `build/<你的名字>/clash.yaml` 拖进窗口（或点「新建」选 Local 导入本地文件）；方式 2 把 `.../clash` 订阅链接粘贴到顶部输入框点「导入 / Import」。
   - **FlClash**：打开左侧 **配置（Profiles）** → 点 `+` → 方式 1 选「文件（File）」导入 `build/<你的名字>/clash.yaml`；方式 2 选「URL」粘贴 `.../clash` 订阅链接。
3. **点击刚导入的配置卡片**，确认它高亮处于生效状态；
4. 打开左侧 **代理（Proxies）**，确认处于 **规则（Rule）** 模式，且 `🚀 节点选择` 默认选中了 `♻️ 自动选择`（会自动测速挑最快的线路，也可以手动点选单个节点）；
5. **打开总开关**：
   - **Clash Verge Rev**：在首页或 **设置（Settings）** 里打开 **系统代理（System Proxy）**。如果希望终端命令、游戏或所有软件都走代理，再按需打开 **虚拟网卡（TUN 模式）**（首次开启需按提示授权安装「服务模式 / Service Mode」）。
   - **FlClash**：在仪表盘点大号 **启动开关（Start）** 启动，并确认 **系统代理（System Proxy）** 已打开（按需开启 TUN 模式）。

#### 备选：Karing 或官方 sing-box（导入 `sing-box.json`，版本需 `>= 1.12`）

- **图形界面（macOS / Windows）**：推荐直接用 [Karing 官方 GitHub Releases](https://github.com/KaringX/karing/releases) 导入 `build/<你的名字>/sing-box.json`；macOS 也可从 [sing-box 官方 Apple 客户端页](https://sing-box.sagernet.org/clients/apple/) 下载独立版客户端（或执行 `brew install sfm`，官方已不再上架 Mac App Store）。
- **命令行**：Linux / macOS 运行 `sudo sing-box run -c build/<你的名字>/sing-box.json`（Windows 需以管理员身份运行 `sing-box.exe run -c build/<你的名字>/sing-box.json`）。该配置已同时开启虚拟网卡（TUN）和本地 `127.0.0.1:7890` 代理端口，启动后即可使用。

---

## 4. 怎么把文件安全传到手机 & 怎么验证连上了？

### 怎么安全传到手机

- **Mac → iPhone / iPad**：优先直接用 **隔空投送（AirDrop）**，点对点传输最安全也最省事。
- **Windows / Android 等其他组合**：可以用微信「文件传输助手」、手机局域网互传或数据线拷贝；**导入客户端成功后，顺手把聊天记录和手机下载文件夹里的原文件删掉**。
- **提醒**：这些文件里包含你的个人节点连接信息，**不要**发到公开微信群、QQ 群、普通明文邮件或公开网盘分享链接。

### 怎么验证已经连上了

打开开关后，用手机或电脑浏览器做两步小测试：
1. 打开 [Google](https://www.google.com) 或 [https://ip.sb](https://ip.sb) —— 页面正常打开，且 `ip.sb` 显示的是你**海外 VPS 所在地区和 IP**，说明代理已经生效！
2. 顺便打开一个国内常用网站或 App（如微信、淘宝）—— 依然秒开不卡顿，说明国内直连分流正常工作。

---

## 5. 新手最常踩的 3 个小坑

1. **电脑用 Clash 导入了，但还是打不开外网**：
   最常见的原因是忘了打开 **「系统代理（System Proxy）」**（FlClash 还需同时打开仪表盘的启动开关），或者导入后没点击选中新导入的那张配置卡片。
2. **iPhone App Store 搜不到 Shadowrocket / Karing / sing-box**：
   中国大陆区 App Store 不上架代理类软件，需要临时切换一个非国区（如美区 / 港区）Apple ID 登录 App Store 下载；装好后可以切回原账号，不影响日常使用。
3. **sing-box 导入报错，提示 DNS 或配置格式不对**：
   本仓库生成的 `sing-box.json` 使用新版本语法，要求官方 `sing-box` 客户端版本 **`>= 1.12`**。升级到最新版即可解决（或者改用 `clash.yaml` / `links.txt`）。

如果确认客户端配置无误但依然连不上，请对照 [常见问题排查](troubleshooting.md) 检查服务器时间同步、安全组端口或直接让 AI 帮你跑 `/baxian-ops` 排查。
