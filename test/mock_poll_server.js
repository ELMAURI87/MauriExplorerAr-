// Mock en memoria del protocolo de sondeo de pasa.jerezflix.com
// (v2.0.23), para probar PollSignaling en local sin el servidor
// PHP real. Uso: node test/mock_poll_server.js [puerto]
// Implementa la misma spec que el servidor PHP:
//   GET  /api/health
//   POST /api/rooms
//   GET  /api/ice
//   POST /api/rooms/{code}/join   {cid, role}
//   POST /api/rooms/{code}/send   {cid, token, msg}
//   GET  /api/rooms/{code}/poll?cid&token&since=N  (long-poll)
//   POST /api/rooms/{code}/leave  {cid, token}
// Capacidad: 1 host + 4 guests. Relay dirigido con msg.to
// (salvo peer-closing, que va a todos), from=cid añadido por el
// servidor, ping -> {"type":"pong"}.
'use strict';
const http = require('http');
const crypto = require('crypto');

const PORT = parseInt(process.argv[2] || '8931', 10);
const LONG_POLL_MS = 3000; // en el PHP real: 15000
const rooms = new Map(); // code -> {peers: Map cid->{role,token,queue,waiter}, seq}

function json(res, status, obj) {
  res.writeHead(status, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify(obj));
}

function readBody(req) {
  return new Promise((resolve) => {
    let data = '';
    req.on('data', (c) => (data += c));
    req.on('end', () => {
      try { resolve(JSON.parse(data || '{}')); } catch { resolve({}); }
    });
  });
}

function peerList(room) {
  return [...room.peers.entries()].map(([cid, p]) => ({ cid, role: p.role }));
}

function deliver(room, fromCid, msg) {
  const directed = msg.to && msg.type !== 'peer-closing' ? String(msg.to) : null;
  for (const [cid, p] of room.peers) {
    if (cid === fromCid) continue;
    if (directed && cid !== directed) continue;
    p.queue.push({ ...msg, from: fromCid, _seq: ++room.seq });
    if (p.waiter) { const w = p.waiter; p.waiter = null; w(); }
  }
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://localhost');
  const path = url.pathname;
  const body = req.method === 'POST' ? await readBody(req) : {};

  if (req.method === 'GET' && path === '/api/health') {
    return json(res, 200, { ok: true, app: 'PasaArchivos', poll: true });
  }
  if (req.method === 'POST' && path === '/api/rooms') {
    let code;
    do { code = crypto.randomBytes(3).toString('hex').toUpperCase(); } while (rooms.has(code));
    rooms.set(code, { peers: new Map(), seq: 0 });
    return json(res, 200, { code });
  }
  if (req.method === 'GET' && path === '/api/ice') {
    return json(res, 200, {
      iceServers: [{ urls: ['stun:stun.cloudflare.com:3478'] }],
      turn: false,
      turnStatus: 'mock',
    });
  }

  const m = path.match(/^\/api\/rooms\/([^/]+)\/(join|send|poll|leave)$/);
  if (!m) return json(res, 404, { error: 'not found' });
  const code = decodeURIComponent(m[1]);
  const action = m[2];
  const room = rooms.get(code);
  if (!room) return json(res, 410, { error: 'room expired' });

  if (action === 'join') {
    const cid = String(body.cid || '');
    const role = body.role === 'host' ? 'host' : 'guest';
    if (!cid) return json(res, 400, { error: 'cid required' });
    const existing = room.peers.get(cid);
    if (!existing) {
      const hosts = [...room.peers.values()].filter((p) => p.role === 'host');
      const guests = [...room.peers.values()].filter((p) => p.role !== 'host');
      if (role === 'host' && hosts.length >= 1)
        return json(res, 409, { error: 'host already present' });
      if (role !== 'host' && guests.length >= 4)
        return json(res, 409, { error: 'room full' });
      room.peers.set(cid, {
        role,
        token: crypto.randomBytes(8).toString('hex'),
        queue: [],
        waiter: null,
      });
      deliver(room, cid, { type: 'peer-joined', cid, role });
    } else {
      existing.token = crypto.randomBytes(8).toString('hex');
    }
    const p = room.peers.get(cid);
    return json(res, 200, {
      type: 'joined',
      cid,
      role: p.role,
      peers: peerList(room),
      peersCount: room.peers.size,
      first: room.peers.size === 1,
      rejoined: !!existing,
      token: p.token,
      seq: room.seq,
    });
  }

  const cid = action === 'poll'
    ? url.searchParams.get('cid') || ''
    : String(body.cid || '');
  const token = action === 'poll'
    ? url.searchParams.get('token') || ''
    : String(body.token || '');
  const peer = room.peers.get(cid);
  if (!peer || peer.token !== token) return json(res, 401, { error: 'bad token' });

  if (action === 'send') {
    const msg = body.msg || {};
    if (msg.type === 'ping') return json(res, 200, { type: 'pong' });
    deliver(room, cid, msg);
    return json(res, 200, { ok: true });
  }
  if (action === 'leave') {
    room.peers.delete(cid);
    deliver(room, cid, { type: 'peer-left', cid });
    if (room.peers.size === 0) rooms.delete(code);
    return json(res, 200, { ok: true });
  }
  // poll (long-poll)
  const since = parseInt(url.searchParams.get('since') || '0', 10);
  const collect = () => peer.queue.filter((x) => x._seq > since);
  let msgs = collect();
  if (msgs.length === 0) {
    await new Promise((resolve) => {
      const t = setTimeout(resolve, LONG_POLL_MS);
      peer.waiter = () => { clearTimeout(t); resolve(); };
    });
    msgs = collect();
  }
  const next = msgs.length ? msgs[msgs.length - 1]._seq : since;
  peer.queue = peer.queue.filter((x) => x._seq > next);
  return json(res, 200, { messages: msgs, next, peers: peerList(room) });
});

server.listen(PORT, () => console.log(`mock poll server on :${PORT}`));
