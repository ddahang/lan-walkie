// LAN Walkie-Talkie PC Base Station
// HTTP static hosting + WebSocket relay (half-duplex arbitration) + UDP broadcast beacon
const http = require('http');
const fs = require('fs');
const path = require('path');
const os = require('os');
const crypto = require('crypto');
const dgram = require('dgram');
const { WebSocketServer } = require('ws');

const PASSWORD = process.env.WALKIE_PASSWORD || process.argv[2] || String(Math.floor(Math.random() * 900000 + 100000));
const CHANNEL = crypto.createHash('sha256').update(PASSWORD).digest('hex').slice(0, 6).toUpperCase();
const HTTP_PORT = 8080;
const BEACON_PORT = 56789;
const PUBLIC_DIR = path.join(__dirname, 'public');

// ---------- HTTP static ----------
const server = http.createServer((req, res) => {
  let urlPath = decodeURIComponent(req.url.split('?')[0]);
  if (urlPath === '/') urlPath = '/index.html';
  const filePath = path.join(PUBLIC_DIR, path.normalize(urlPath).replace(/^([/\\])+/, ''));
  if (!filePath.startsWith(PUBLIC_DIR)) { res.writeHead(403); res.end(); return; }
  fs.readFile(filePath, (err, data) => {
    if (err) { res.writeHead(404); res.end('Not Found'); return; }
    const ext = path.extname(filePath).toLowerCase();
    const mime = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css', '.png': 'image/png', '.ico': 'image/x-icon' }[ext] || 'application/octet-stream';
    res.writeHead(200, { 'Content-Type': mime });
    res.end(data);
  });
});

// ---------- WebSocket relay (half-duplex) ----------
const wss = new WebSocketServer({ server });
const clients = new Map(); // ws -> {id, name}
let talker = null;         // current speaker ws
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
      // Audio stream: only the current speaker is valid, forward to all others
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
        console.log(`[auth] ${client.name} joined channel ${CHANNEL}`);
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
    console.log(`[-] ${client.name} disconnected, online: ${clients.size}`);
  });
  console.log(`[+] New connection ${req.socket.remoteAddress}, online: ${clients.size}`);
});

// ---------- UDP broadcast beacon (for App/other clients to auto-discover) ----------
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
udp.on('error', (e) => console.error('UDP error:', e.message));

server.listen(HTTP_PORT, '0.0.0.0', () => {
  const nets = os.networkInterfaces();
  const ips = [];
  for (const list of Object.values(nets)) {
    for (const n of list) if (n.family === 'IPv4' && !n.internal) ips.push(n.address);
  }
  console.log('================================================');
  console.log('  LAN Walkie-Talkie base station started');
  console.log(`  Channel:  ${CHANNEL}`);
  console.log(`  Password: ${PASSWORD}   (change via WALKIE_PASSWORD env or CLI arg)`);
  console.log(`  Web entry (other devices should access via LAN):`);
  ips.forEach(ip => console.log(`    http://${ip}:${HTTP_PORT}`));
  console.log(`  WebSocket: ws://<above-IP>:${HTTP_PORT}`);
  console.log(`  UDP beacon: port ${BEACON_PORT}, every 3s`);
  console.log('================================================');
});
