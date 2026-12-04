// 局域网对讲机 PC 单文件版（Electron 便携版）
// 主进程：内嵌基站服务（HTTP + WebSocket 中继 + UDP 信标）+ 独立窗口 UI（不再依赖浏览器）
const { app, BrowserWindow, session, shell, Tray, Menu, clipboard, nativeImage } = require('electron');
const http = require('http');
const fs = require('fs');
const path = require('path');
const os = require('os');
const crypto = require('crypto');
const dgram = require('dgram');
const { WebSocketServer } = require('ws');

const BEACON_PORT = 56789;
const PREFERRED_PORT = 8080;
let HTTP_PORT = PREFERRED_PORT;

// ---------- 启动诊断日志（写入 %TEMP%，便于排查静默退出） ----------
const LOG_FILE = path.join(os.tmpdir(), 'lanwalkie-electron.log');
function dlog(...args) {
  try { fs.appendFileSync(LOG_FILE, new Date().toISOString() + ' ' + args.join(' ') + '\n'); } catch { }
}
dlog('--- main.js loaded, pid=' + process.pid);
process.on('uncaughtException', (e) => dlog('uncaughtException:', (e && e.stack) || String(e)));
process.on('unhandledRejection', (e) => dlog('unhandledRejection:', (e && (e.stack || e.message)) || String(e)));

// ---------- 频道口令：持久化，重启后频道号/口令保持不变 ----------
let PASSWORD = null;
const cfgPath = () => path.join(app.getPath('userData'), 'channel.json');
try {
  const saved = JSON.parse(fs.readFileSync(cfgPath(), 'utf8'));
  if (saved && typeof saved.pwd === 'string' && saved.pwd) PASSWORD = saved.pwd;
} catch { /* 首次运行 */ }
if (!PASSWORD) {
  PASSWORD = String(Math.floor(Math.random() * 900000 + 100000));
  try { fs.writeFileSync(cfgPath(), JSON.stringify({ pwd: PASSWORD }), 'utf8'); } catch { }
}
const CHANNEL = crypto.createHash('sha256').update(PASSWORD).digest('hex').slice(0, 6).toUpperCase();

function lanIp() {
  const nets = os.networkInterfaces();
  for (const list of Object.values(nets)) {
    for (const n of list) if (n.family === 'IPv4' && !n.internal) return n.address;
  }
  return null;
}

// ---------- 网页：注入频道配置，pc=1 时由页面自己手动加入频道 ----------
function pageHtml(pc) {
  const p = path.join(__dirname, 'public', 'index.html');
  let html = fs.readFileSync(p, 'utf8');
  const host = lanIp() ? lanIp() + ':' + HTTP_PORT : 'localhost:' + HTTP_PORT;
  const cfg = 'window.WALKIE_CFG = ' + JSON.stringify({ pwd: PASSWORD, channel: CHANNEL, host, pc: !!pc }) + ';';
  return html.replace('/*__WALKIE_CFG__*/', cfg);
}

// ---------- HTTP 静态服务 ----------
const server = http.createServer((req, res) => {
  const u = new URL(req.url, 'http://localhost');
  if (u.pathname === '/' || u.pathname === '/index.html') {
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
    res.end(pageHtml(u.searchParams.get('pc') === '1'));
    return;
  }
  res.writeHead(404); res.end('Not Found');
});

// ---------- WebSocket 中继（半双工仲裁） ----------
const wss = new WebSocketServer({ server });
const clients = new Map(); // ws -> {id, name}
let talker = null;
let nextId = 1;

function peerList() {
  return [...clients.values()].map(c => ({ id: c.id, name: c.name }));
}
function broadcast(obj, exclude = null) {
  const data = JSON.stringify(obj);
  for (const [ws] of clients) {
    if (ws !== exclude && ws.readyState === 1) ws.send(data);
  }
}

wss.on('connection', (ws, req) => {
  const client = { id: nextId++, name: '设备' + (nextId - 1), ws };
  clients.set(ws, client);
  ws.on('message', (data, isBinary) => {
    if (isBinary) {
      if (talker === ws) {
        for (const [other] of clients) {
          if (other !== ws && other.readyState === 1) other.send(data, { binary: true });
        }
      }
      return;
    }
    let msg;
    try { msg = JSON.parse(data.toString()); } catch { return; }
    switch (msg.type) {
      case 'hello':
        if (String(msg.pwd || '') !== PASSWORD) {
          ws.send(JSON.stringify({ type: 'auth-failed', reason: '频道口令错误' }));
          setTimeout(() => ws.close(1008, 'bad password'), 200);
          return;
        }
        client.name = String(msg.name || client.name).slice(0, 20);
        ws.send(JSON.stringify({ type: 'welcome', id: client.id, self: client.name, channel: CHANNEL }));
        broadcast({ type: 'peers', peers: peerList() });
        break;
      case 'talk-start':
        if (talker === null) {
          talker = ws;
          ws.send(JSON.stringify({ type: 'talk-granted' }));
          broadcast({ type: 'talk-start', id: client.id, name: client.name }, ws);
        } else {
          const t = clients.get(talker);
          ws.send(JSON.stringify({ type: 'talk-busy', talker: t ? t.name : '?' }));
        }
        break;
      case 'talk-end':
        if (talker === ws) {
          talker = null;
          broadcast({ type: 'talk-end', id: client.id });
        }
        break;
    }
  });
  ws.on('close', () => {
    clients.delete(ws);
    if (talker === ws) {
      talker = null;
      broadcast({ type: 'talk-end', id: client.id });
    }
    broadcast({ type: 'peers', peers: peerList() });
  });
});

// ---------- UDP 广播信标（供 APP 自动发现） ----------
const udp = dgram.createSocket({ type: 'udp4', reuseAddr: true });
function beacon() {
  const payload = Buffer.from(JSON.stringify({
    app: 'lan-walkie',
    port: HTTP_PORT,
    ch: CHANNEL,
    name: os.hostname() + '-BaseStation',
  }));
  udp.send(payload, BEACON_PORT, '255.255.255.255');
}
udp.bind(() => {
  udp.setBroadcast(true);
  beacon();
  setInterval(beacon, 3000);
});
udp.on('error', () => { });

// ---------- 端口占用时自动顺延 ----------
function listenHttp() {
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(HTTP_PORT, '0.0.0.0', () => { server.off('error', reject); resolve(); });
  });
}
async function startServer() {
  for (let i = 0; i < 10; i++) {
    try { await listenHttp(); return; }
    catch (e) {
      if (e && e.code === 'EADDRINUSE') { HTTP_PORT++; server.closeAllConnections && server.closeAllConnections(); continue; }
      throw e;
    }
  }
  throw new Error('8080~8089 端口均被占用');
}

// ---------- Electron 窗口 + 托盘常驻 ----------
let win = null;
let tray = null;
let quitting = false;
let firstHideTip = true;

function accessInfo() {
  const ip = lanIp();
  const addr = ip ? `http://${ip}:${HTTP_PORT}` : `http://localhost:${HTTP_PORT}`;
  return `局域网对讲机接入信息\n地址：${addr}\n频道号：${CHANNEL}\n口令：${PASSWORD}`;
}

function showWindow() {
  if (!win) { createWindow(); return; }
  if (win.isMinimized()) win.restore();
  win.show();
  win.focus();
}

function createTray() {
  // 打包后 app.ico 在 resources 目录（asar 内图标托盘不可靠）
  const iconPath = app.isPackaged
    ? path.join(process.resourcesPath, 'app.ico')
    : path.join(__dirname, 'app.ico');
  tray = new Tray(nativeImage.createFromPath(iconPath));
  tray.setToolTip('局域网对讲机 · 基站运行中');
  tray.setContextMenu(Menu.buildFromTemplate([
    { label: '显示窗口', click: showWindow },
    { label: '复制接入信息', click: () => clipboard.writeText(accessInfo()) },
    { type: 'separator' },
    { label: '退出', click: () => { quitting = true; app.quit(); } },
  ]));
  tray.on('double-click', showWindow);
}

function createWindow() {
  win = new BrowserWindow({
    width: 470,
    height: 820,
    useContentSize: true, // 尺寸指客户区，与 WebView2 版一致，高 DPI 下版式稳定
    minWidth: 420,
    minHeight: 620,
    title: '局域网对讲机（by:吾爱dingqh）',
    backgroundColor: '#0D1321',
    autoHideMenuBar: true,
    icon: path.join(__dirname, 'app.ico'),
    webPreferences: {
      contextIsolation: true,
      nodeIntegration: false,
      backgroundThrottling: false, // 隐藏到托盘时渲染层不降频，音频/列表实时更新
    },
  });
  win.setMenuBarVisibility(false);
  // 页面 <title> 不要覆盖窗口标题
  win.on('page-title-updated', (e) => e.preventDefault());
  win.loadURL('http://localhost:' + HTTP_PORT + '/?pc=1');
  // 禁止 Ctrl+滚轮 / 捏合缩放打乱版式（必须等渲染帧就绪，刚创建就调会抛异常导致主进程崩溃）
  win.webContents.on('dom-ready', () => {
    try { win.webContents.setVisualZoomLevelLimits(1, 1); } catch { }
  });
  // 页面里的"复制地址"等如果用 window.open，转交给系统浏览器
  win.webContents.setWindowOpenHandler(({ url }) => {
    shell.openExternal(url);
    return { action: 'deny' };
  });
  // 点 × → 隐藏到托盘常驻，不退出；托盘"退出"才真正停服
  win.on('close', (e) => {
    if (!quitting) {
      e.preventDefault();
      win.hide();
      if (firstHideTip) {
        firstHideTip = false;
        try {
          tray.displayBalloon({ title: '局域网对讲机', content: '已最小化到托盘，基站继续运行。双击托盘图标可打开窗口。' });
        } catch { /* 非 Windows 或不支持时忽略 */ }
      }
    }
  });
  win.on('closed', () => { win = null; });
}

const gotLock = app.requestSingleInstanceLock();
dlog('singleInstanceLock=' + gotLock);
if (!gotLock) {
  app.quit();
} else {
  app.on('second-instance', () => showWindow());

  app.whenReady().then(async () => {
    dlog('app ready');
    // 放行麦克风权限（Electron 默认拒绝会阻断 getUserMedia）
    session.defaultSession.setPermissionRequestHandler((wc, permission, cb) => {
      cb(permission === 'media');
    });
    session.defaultSession.setPermissionCheckHandler((wc, permission) => permission === 'media');

    await startServer();
    dlog('server started on port ' + HTTP_PORT);
    beacon();
    createTray();
    dlog('tray created');
    createWindow();
    dlog('window created');
  });

  app.on('before-quit', () => { quitting = true; dlog('before-quit'); });

  // 常驻：窗口隐藏到托盘后这里不会触发；托盘"退出"走 before-quit
  app.on('window-all-closed', () => { dlog('window-all-closed'); });
}
