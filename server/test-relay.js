// Test: two client connections, verifying half-duplex arbitration and audio forwarding
const WebSocket = require('ws');
const url = 'ws://127.0.0.1:8080';
const log = (tag, m) => console.log(`[${tag}]`, m);

function client(tag) {
  const ws = new WebSocket(url);
  const state = { events: [] };
  ws.on('open', () => ws.send(JSON.stringify({ type: 'hello', name: tag, pwd: process.env.WALKIE_PASSWORD || '123456' })));
  ws.on('message', (data, isBinary) => {
    if (isBinary) { state.events.push('audio:' + data.length); return; }
    const msg = JSON.parse(data.toString());
    state.events.push(msg.type);
    log(tag, JSON.stringify(msg).slice(0, 120));
  });
  return { ws, state };
}

(async () => {
  await new Promise(r => setTimeout(r, 300));
  const A = client('A');
  const B = client('B');
  await new Promise(r => setTimeout(r, 500));

  // A requests to speak -> should get talk-granted, B receives talk-start
  A.ws.send(JSON.stringify({ type: 'talk-start' }));
  await new Promise(r => setTimeout(r, 300));

  // B requests to speak -> should get talk-busy
  B.ws.send(JSON.stringify({ type: 'talk-start' }));
  await new Promise(r => setTimeout(r, 300));

  // A sends 1280 bytes of audio -> B should receive audio:1280
  A.ws.send(Buffer.alloc(1280, 7), { binary: true });
  await new Promise(r => setTimeout(r, 300));

  // A releases -> B receives talk-end
  A.ws.send(JSON.stringify({ type: 'talk-end' }));
  await new Promise(r => setTimeout(r, 300));

  // B speaks again after release -> should get talk-granted
  B.ws.send(JSON.stringify({ type: 'talk-start' }));
  await new Promise(r => setTimeout(r, 300));

  const ok = B.state.events.includes('audio:1280')
    && B.state.events.includes('talk-start')
    && A.state.events.includes('talk-granted')
    && B.state.events.filter(e => e === 'talk-busy').length === 1
    && B.state.events.includes('talk-granted');

  console.log('\n--- Verification result:', ok ? 'ALL PASS ✅' : 'FAIL ❌', '---');
  console.log('A events:', A.state.events.join(','));
  console.log('B events:', B.state.events.join(','));
  A.ws.close(); B.ws.close();
  process.exit(ok ? 0 : 1);
})();
