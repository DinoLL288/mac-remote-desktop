// local-relay.js — a minimal relay server for testing, no dependencies.
//
// Same room/code protocol as the Cloudflare Worker (relay/worker.js +
// relay/room-relay.js), implemented with only Node's built-in http +
// crypto modules, so the relay flow can be tested on this machine
// without deploying anything to Cloudflare:
//   PORT=8787 node relay/local-relay.js
//   # then point RelayConfig at ws://127.0.0.1:8787/ws,
//   # or run: node relay/test-relay.mjs
//
// This is a DEV/TEST fallback only — do not expose it to the
// internet. The real relay is the Cloudflare Worker: it has a valid
// public TLS cert, which is what makes Charlotte's browser trust it.
// This local server is plain ws://, so a browser page served over
// https:// cannot connect to it (mixed content) — it is for
// Node-to-Node tests and for Luke testing on localhost only.
//
// No video is decoded, stored or logged here either: messages are
// forwarded verbatim, and the only logging is room counts.

import http from "node:http";
import crypto from "node:crypto";

const PORT = Number(process.env.PORT || 8787);
const CODE_RE = /^\d{6}$/;
const MAX_ROOMS = 50;
const ROOM_TTL_MS = 10 * 60 * 1000;
const MAX_FAILED_JOINS = 5;
const MAX_TEXT_BYTES = 64 * 1024;
const MAX_BINARY_BYTES = 4 * 1024 * 1024;

const rooms = new Map(); // code -> { host, viewer, createdAt }
const failedJoins = new Map(); // code -> count

function expired(room) {
  return Date.now() - room.createdAt > ROOM_TTL_MS;
}

function sendText(peer, obj) {
  sendFrame(peer.socket, 0x1, Buffer.from(JSON.stringify(obj)));
}

function closePeer(peer, code, reason) {
  try {
    sendFrame(peer.socket, 0x8, Buffer.from(String(code)));
  } catch { /* already closed */ }
  try { peer.socket.destroy(); } catch { /* already closed */ }
}

// --- WebSocket framing (RFC 6455, server side) ---------------------------
// Client frames are masked; server frames are never masked.
// Fragmented messages are not supported — a fragmented frame closes
// the connection, same as the Mac host's WebSocketServer.

function sendFrame(socket, opcode, payload) {
  const header = [0x80 | opcode];
  if (payload.length < 126) header.push(payload.length);
  else if (payload.length <= 0xffff) {
    header.push(126, (payload.length >> 8) & 0xff, payload.length & 0xff);
  } else {
    header.push(127);
    const len = Buffer.alloc(8);
    len.writeBigUInt64BE(BigInt(payload.length));
    return socket.write(Buffer.concat([Buffer.from(header), len, payload]));
  }
  socket.write(Buffer.concat([Buffer.from(header), payload]));
}

function parseFrames(peer, chunk) {
  peer.buffer = Buffer.concat([peer.buffer, chunk]);
  for (;;) {
    const buf = peer.buffer;
    if (buf.length < 2) return;
    const fin = (buf[0] & 0x80) !== 0;
    const opcode = buf[0] & 0x0f;
    const masked = (buf[1] & 0x80) !== 0;
    let length = buf[1] & 0x7f;
    let offset = 2;
    if (length === 126) {
      if (buf.length < 4) return;
      length = (buf[2] << 8) | buf[3];
      offset = 4;
    } else if (length === 127) {
      if (buf.length < 10) return;
      const raw = buf.readBigUInt64BE(2);
      if (raw > BigInt(Number.MAX_SAFE_INTEGER)) return closePeer(peer, 1009, "length too large");
      length = Number(raw);
      offset = 10;
    }
    const cap = opcode === 0x2 ? MAX_BINARY_BYTES : MAX_TEXT_BYTES;
    if (length > cap) return closePeer(peer, 1009, "frame too large");
    if (!masked) return closePeer(peer, 1002, "client frame must be masked");
    if (buf.length < offset + 4) return;
    const mask = buf.subarray(offset, offset + 4);
    offset += 4;
    if (buf.length < offset + length) return;
    const payload = Buffer.from(buf.subarray(offset, offset + length));
    for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i % 4];
    peer.buffer = buf.subarray(offset + length);
    if (!fin) return closePeer(peer, 1002, "fragmented frames not supported");
    handleFrame(peer, opcode, payload);
    if (peer.socket.destroyed) return;
  }
}

function handleFrame(peer, opcode, payload) {
  if (opcode === 0x8) return closePeer(peer, 1000, "close");
  if (opcode === 0x9) return sendFrame(peer.socket, 0xa, payload); // ping -> pong
  if (opcode === 0xa) return; // pong, ignore
  if (opcode !== 0x1 && opcode !== 0x2) return closePeer(peer, 1002, "unknown opcode");
  if (peer.paired) return forward(peer, opcode, payload);
  if (opcode !== 0x1) return; // first message must be JSON text
  let msg;
  try { msg = JSON.parse(payload.toString("utf8")); } catch { return; }
  if (!msg || typeof msg !== "object") return;
  if (msg.role === "host" && msg.t === "register") register(peer, msg.code);
  else if (msg.role === "viewer" && msg.t === "join") join(peer, msg.code);
}

function register(peer, code) {
  if (typeof code !== "string" || !CODE_RE.test(code)) return sendText(peer, { t: "error", reason: "bad-code" });
  const existing = rooms.get(code);
  if (existing && !expired(existing)) return sendText(peer, { t: "error", reason: "room-busy" });
  if (existing) rooms.delete(code);
  if (rooms.size >= MAX_ROOMS) return sendText(peer, { t: "error", reason: "room-full" });
  rooms.set(code, { host: peer, viewer: null, createdAt: Date.now() });
  peer.role = "host";
  peer.code = code;
  sendText(peer, { t: "registered" });
  console.log(`room registered (${rooms.size} live)`);
}

function join(peer, code) {
  if (typeof code !== "string" || !CODE_RE.test(code)) return sendText(peer, { t: "error", reason: "bad-code" });
  const room = rooms.get(code);
  if (!room) return failedJoin(peer, code, "no-room");
  if (expired(room)) {
    rooms.delete(code);
    return failedJoin(peer, code, "code-expired");
  }
  if (room.viewer) return sendText(peer, { t: "error", reason: "room-busy" });
  room.viewer = peer;
  peer.role = "viewer";
  peer.code = code;
  peer.paired = true;
  room.host.paired = true;
  failedJoins.delete(code);
  sendText(room.host, { t: "paired" });
  sendText(peer, { t: "paired" });
}

function failedJoin(peer, code, reason) {
  const count = (failedJoins.get(code) || 0) + 1;
  failedJoins.set(code, count);
  if (count >= MAX_FAILED_JOINS) {
    failedJoins.delete(code);
    sendText(peer, { t: "error", reason: "too-many-attempts" });
  } else {
    sendText(peer, { t: "error", reason });
  }
}

function forward(peer, opcode, payload) {
  const room = peer.code ? rooms.get(peer.code) : null;
  if (!room) return;
  const other = peer.role === "host" ? room.viewer : room.host;
  if (!other) return;
  try { sendFrame(other.socket, opcode, payload); } catch { /* peer gone */ }
}

function onClose(peer) {
  if (!peer.code) return;
  const room = rooms.get(peer.code);
  if (!room) return;
  if (peer.role === "host") {
    if (room.viewer) sendText(room.viewer, { t: "host-left" });
    rooms.delete(peer.code);
    console.log(`room closed (${rooms.size} live)`);
  } else if (peer.role === "viewer") {
    room.viewer = null;
    if (room.host) {
      room.host.paired = false;
      sendText(room.host, { t: "viewer-left" });
    }
  }
  peer.paired = false;
}

// --- HTTP upgrade ---------------------------------------------------------

const server = http.createServer((req, res) => {
  if (req.url === "/" || req.url === "/health") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ ok: true, service: "mac-remote-relay-local", version: "v2" }));
  } else {
    res.writeHead(404);
    res.end("Not found");
  }
});

server.on("upgrade", (req, socket) => {
  const url = new URL(req.url || "/", "http://localhost");
  const key = req.headers["sec-websocket-key"];
  if (url.pathname !== "/ws" || !key) {
    socket.write("HTTP/1.1 400 Bad Request\r\n\r\n");
    socket.destroy();
    return;
  }
  const accept = crypto
    .createHash("sha1")
    .update(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
    .digest("base64");
  socket.write(
    "HTTP/1.1 101 Switching Protocols\r\n" +
      "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
      `Sec-WebSocket-Accept: ${accept}\r\n\r\n`
  );
  const peer = { socket, role: null, code: null, paired: false, buffer: Buffer.alloc(0) };
  socket.on("data", (chunk) => parseFrames(peer, chunk));
  socket.on("close", () => onClose(peer));
  socket.on("error", () => onClose(peer));
});

const isMain = process.argv[1] && import.meta.url === `file://${process.argv[1]}`;
if (isMain) {
  server.listen(PORT, "127.0.0.1", () => {
    console.log(`local relay listening on ws://127.0.0.1:${PORT}/ws`);
  });
}

export { server };
