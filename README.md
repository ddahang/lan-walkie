# 局域网对讲机（LAN Walkie-Talkie）

一个**纯局域网、零流量、免注册**的半双工对讲通讯工具。同一 WiFi 下的手机、平板、电脑可以互相语音通话，无需互联网、无需服务器、无需电话号码，按一下说话、松开就能听到对方。

三端共用同一套协议，可跨平台互通：**Android App ↔ iOS App ↔ PC 客户端 ↔ 手机浏览器网页版**。

> by：吾爱dingqh

---

## 一、它是怎么工作的

选一台设备当"基站"（服务端），其余设备作为客户端连接它：

```
                    ┌──────────────────────────┐
                    │   基站（服务端）          │
                    │  PC / Android / iOS      │
                    │  HTTP :8080 + WS + UDP   │
                    └────────────┬─────────────┘
                                 │  局域网 WiFi
        ┌────────────┬────────────┼────────────┬────────────┐
     Android App   iOS App    PC 客户端   手机浏览器    其他设备
```

- **基站**：运行一个轻量 HTTP + WebSocket 服务（默认端口 8080），负责鉴权、半双工发言权仲裁、音频转发
- **发现**：基站每 3 秒向 `255.255.255.255:56789` 广播 UDP 信标，App 自动发现附近频道，不用手输 IP
- **语音**：客户端采集麦克风 → 编码 → 通过 WebSocket 发给基站 → 基站转发给其他客户端 → 播放
- **半双工（PTT）**：同一时刻只有一个人能说话，按住"说话"键获得发言权，别人此时只能听；松开后释放，其他人才能说
- **VOX 声控**：可选模式，检测到说话声自动发射、静音自动释放，不用一直按着按钮

**全程数据都在本地局域网内，不经过任何外部服务器。**

---

## 二、功能特性

| 功能 | 说明 |
|---|---|
| **跨平台互通** | Android / iOS / PC / 浏览器四端同一协议，可互相通话 |
| **自动发现频道** | UDP 广播信标，App 打开就列出附近基站，无需手输 IP |
| **跨网段搜索** | UDP 不跨网段时（不同部门/不同 VLAN），可手动触发逐个探测 20 个常见网段；填了口令能扫到即自动校验加入 |
| **半双工 PTT** | 按住说话，发言权互斥，避免多人同时说话的混乱 |
| **VOX 声控** | 三档灵敏度（低/中/高），检测到人声自动发射，静音自动释放，带首字预缓冲防吞字 |
| **音质增强** | 语音通话模式 + 播放积压自动丢帧，降低延迟、减少回声 |
| **频道口令** | SHA-256 派生 6 位频道号，口令错误无法接入；App 按 IP 记住口令 |
| **接入信息复制** | 一键复制地址、口令，方便分享给别人 |
| **二维码接入** | 主机界面生成二维码，手机扫码直接打开网页版 |
| **多人在线** | 实时显示频道内成员列表与 nickname |
| **心跳保活** | WebSocket 定期 ping，掉线自动重连 |
| **PC 常驻** | 关闭窗口隐藏到系统托盘，基站继续运行，不影响使用 |

---

## 三、下载与安装

### Android（安卓 6.0+）

- 下载地址（当前 v1.9）：
  ```
  https://github.com/ddahang/lan-walkie/releases/download/android-latest/LANWalkie-Android-v1.9.apk
  ```
- 安装：把 APK 传到手机，点击安装；首次使用需授权**录音（麦克风）**和**局域网/WiFi 信息**权限

### iOS（iOS 16+，TrollStore 巨魔）

- 下载地址（TrollStore 直接打开链接即可，无需登录 GitHub）：
  ```
  https://github.com/ddahang/lan-walkie/releases/download/ipa-latest/LanWalkie-ios-v1.10.2.ipa
  ```
- 安装：下载后用 **TrollStore** 打开 IPA，点 Install 安装，永久有效、无需 Apple 账号
- 适用系统：iOS 16.0 – 16.6.1（TrollStore 支持范围）
- v1.10.2 修复：① **本机地址取错**——创建频道页显示的「本机地址」不再取蜂窝/VPN 地址（如 `10.50.60.225`），改为按网卡名严格取 WiFi（`en0`）地址，从后台切回前台会自动刷新；② **加入页整页可滚动**——跨网段搜索面板展开后，搜索结果不再被挤出屏幕、小屏也能滚动查看
- v1.10.1 新增：**跨网段搜索**（与安卓 v1.10.1 对齐）——不同部门/不同网段搜不到频道时，可手动触发逐个探测网段内的基站。默认分三批扫描常见网段（TP-Link/小米/华为/荣耀/华硕/企业 10.x 等 20 个网段），批次间隔 400ms；填了频道口令则扫到基站自动校验，口令正确直接加入并停止扫描，口令错误标记后继续扫；未填口令则找到即停、列表展示，点击再输口令。已加入过的基站网段会被记住并优先扫描
- v1.9.5 修复：根治说话「无声音」——v1.9.4 自实现重采样循环里遗留每个 buffer 最多输出 4 个样本的上限（emitted<4），导致 48kHz 输入每 21ms 只输出 4 个 16kHz 样本（正常应约 341 个），人声被抽成孤立点、RMS 被噪声门滤成静音。移除该上限，由相位累加 nextOutPos 自然限速到 16kHz。
- v1.9.4 修复：根治说话时的"刺啦"音——弃用 AVAudioConverter（它每个采集 buffer 边界会 flush 重采样滤波器，产生周期性脉冲噪声），改为自实现的跨 buffer 连续重采样（二阶低通抗混叠 + 3:1 整数抽取）
- v1.9.3 修复：消除说话时的"刺啦"底噪——关闭 voiceChat 的 AGC（安静时放大底噪的主因）、移除无效的 16kHz 采样率设置、48k→16k 降采样改用最高质量，并对安静帧加噪声门
- v1.9.2 修复：修复了「按住说话/自己说话/声控」闪退（采集侧 installTap 不再硬编码 16kHz，改为跟随硬件格式后用转换器降采样，与播放侧对称）；deployment target 保持 iOS 16.0，兼容 iOS 16+
- v1.9.1 修复：修复了「听别人说话」闪退与巨魔安装报 `Parse Error 301` 的问题；换新文件名并修正打包结构
- 首次打开会弹「**允许连接本地网络**」，必须点允许，否则发现不了附近频道
- 说明：iOS 没有真正的后台常驻，建议让 PC 或安卓设备当基站，iPhone 作为客户端使用

### PC（Windows）

两个版本，二选一：

| 版本 | 下载 | 特点 |
|---|---|---|
| **WebView2 版（推荐日常用）** | [GitHub 直链](https://github.com/ddahang/lan-walkie/releases/download/pc-latest/LANWalkie-WebView2-v1.9.exe) | 6.6 MB，秒开；需系统已装 WebView2 运行时（Win11 自带，Win10 多数已有） |
| **单文件便携版** | 网盘链接（文件较大，不放在 GitHub） | 106 MB，自带运行环境；拷给别人、对方电脑没 WebView2 时用；首次启动需解压 60–90 秒 |

- 使用：双击 exe 即可。启动后基站自动运行，PC 自己**不会自动入频**，需点一下「点击加入频道」才占麦克风
- 关闭窗口会隐藏到系统托盘，基站继续运行；右键托盘图标可「显示窗口 / 复制接入信息 / 退出」
- 支持 DPI 自适应缩放，跨屏、150% 缩放下版式正常

### 手机浏览器（无需安装）

任何设备打开浏览器访问基站地址即可，例如 `http://192.168.1.10:8080`，页面会自动注入频道配置，进入后按住说话即可。

---

## 四、快速开始（三步通话）

1. **搭基站**：在一台设备上选「创建频道 / 启动基站」，设置昵称、频道名、口令（或用随机口令），基站开始运行
2. **加入频道**：其他设备打开 App，附近频道会自动出现在列表里，点选输入口令加入；或用浏览器扫码 / 手动输入 `http://<基站IP>:8080` 加入
3. **开始对讲**：按住大圆钮「按住说话」，说话，松开；或者开启 VOX 声控模式，直接说话即可

> 小技巧：把基站设备的「接入信息」（地址 + 口令）复制发给对方，对方粘贴就能加入。

---

## 五、项目结构

```
局域网对讲机/
├── android/              Android 客户端（Kotlin，v1.9）
│   └── app/src/main/java/com/kang/walkie/
├── ios/                  iOS 客户端（SwiftUI，v1.10.2）
│   ├── LanWalkie/*.swift
│   ├── project.yml       XcodeGen 配置（版本号在此）
│   └── build-trollstore.sh   假签名 IPA 打包脚本
├── pc-webview2/          PC WebView2 版（Go + Win32 自建窗口，6.6MB）
│   ├── main.go           内嵌 HTTP/WS/信标服务 + 窗口/托盘
│   └── public/           内嵌网页（从 server/public 同步）
├── pc-electron/          PC Electron 单文件版（106MB，便携分发用）
│   ├── main.js           内嵌服务 + 窗口/托盘
│   └── sync-ui.js        同步网页到本目录
├── server/               网页版 / 通用服务端（Node.js）
│   ├── server.js         HTTP + WebSocket 中继 + UDP 信标
│   └── public/index.html 网页版 UI（三端共用，唯一源）
├── .github/workflows/    CI 自动构建
│   ├── build-trollstore-ipa.yml   iOS IPA → Release
│   └── build-ios.yml              iOS 构建（备用）
└── README.md             本文档
```

**UI 唯一源**是 `server/public/index.html`，网页版、WebView2 版、Electron 版都从这里同步。

---

## 六、构建方式

### 服务端 / 网页版

```bash
cd server
npm install
node server.js              # 默认口令随机，也可 node server.js 123456 或用 WALKIE_PASSWORD 环境变量
```

打开 `http://localhost:8080` 即可。

### Android

用 Android Studio 打开 `android/` 目录，Gradle 构建 APK。发版时同步更新 `android/app/build.gradle.kts` 的 `versionCode` 和 `versionName`。

### iOS

```bash
cd ios
xcodegen generate --spec project.yml
bash build-trollstore.sh    # 需在 macOS 上运行，产出 LanWalkie-ios-v<版本>.ipa
```

或直接依赖 GitHub Actions：push 到 `main`（改动 `ios/**` 或工作流）会自动构建并把 IPA 发布到 Release `ipa-latest`。版本号在 `ios/project.yml` 的 `CFBundleShortVersionString`，改它即可，IPA 文件名自动带新版本号。

### PC WebView2 版

```bash
cd pc-webview2
go build -mod=vendor -trimpath -ldflags "-s -w -H windowsgui" -o 局域网对讲机-WebView2版.exe .
```

### PC Electron 单文件版

```bash
cd pc-electron
node sync-ui.js
npx electron-builder --win portable
```

---

## 七、协议说明（供二次开发）

- **传输**：WebSocket（音频二进制帧 + JSON 控制帧），HTTP 端口 8080
- **发现**：UDP 广播 `255.255.255.255:56789`，3 秒一次，JSON 信标含地址、频道名、频道号
- **控制帧**（JSON）：`hello`（带口令鉴权）→ `welcome` / `auth-failed`；`talk-start` → `talk-granted` / `talk-busy`；`talk-end`；`peers`（在线成员）；心跳 ping/pong
- **音频帧**：二进制；只有当前持有发言权的客户端发出的音频会被基站转发给其他客户端
- **口令**：频道号 = `SHA256(口令).hex().slice(0,6).toUpperCase()`；`hello` 帧校验口令明文是否匹配

三端实现文件：`server/server.js`（Node）、`ios/LanWalkie/WalkieEngine.swift`（Swift）、`android/.../MainActivity.kt`（Kotlin）。协议保持一致即可互通。

---

## 八、已知限制

> ⚠️ **iOS 端已知问题（v1.10.2 仍未修复）：本机讲话时其他设备听不到声音。**
> 现象：iOS 端按住说话 / 声控模式均正常不闪退、也无「刺啦」杂音，但对端完全收不到人声；iOS 端收听别人说话正常。
> 已排查（v1.9.5）：v1.9.4 自实现重采样循环遗留的每 buffer 最多输出 4 个样本上限（`emitted<4`）已移除，模拟验证输出速率正常（约 16000 样本/秒），因此「无声音」另有原因。
> 待排查方向：① 采集链路实际 PCM 数据是否为静音（音频会话路由 / 麦克风权限 / 噪声门阈值误杀）；② VOX / 话权授权与帧发送链路；③ 服务端 talker 授权后的帧转发。
> 临时替代：发言端请用 Android / PC / 浏览器端，iOS 端收听不受影响。

- iOS 无真正后台常驻：锁屏且无人说话时系统可能挂起 socket，基站角色请交给 PC / Android
- iOS 首次使用必须允许「本地网络」权限，否则 UDP 发现失效（可在系统设置里补开）
- PC 单文件版首次启动需解压 60–90 秒（还原精灵 / 杀软环境更慢）；日常自用建议 WebView2 版
- 仅限同一局域网使用，不支持跨网段 / 互联网对讲（设计如此，保证零流量与隐私）
