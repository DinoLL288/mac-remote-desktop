// RelayRoom — Cloudflare Durable Object that pairs one Mac host
// with one browser viewer by a 6-digit code.
//
// The relay NEVER decodes, stores or logs video: after pairing it
// forwards messages verbatim (text JSON and binary frames) between
// the two sockets and nothing else. It never logs message contents
// or codes — there is no console.log of any traffic in this file.
//
// Why the classic WebSocket API, not the hibernation API:
// state.acceptWebSocket() lets a Durable Object hibernate, and on
// wake the in-memory room table would be gone. Using socket.accept()
// with addEventListener keeps this object awake while a session is
// live, so the room table stays in memory for the whole session.
// Trade-off: the object stays awake during a session. For one
// host + one viewer that is fine; this is not a multi-tenant service.
//
// Protocol (relay control messages — consumed here, never forwarded):
//   Host:   {"t":"register","role":"host","code":"482910"}
//   Viewer: {"t":"join","role":"viewer","code":"482910"}
//   Relay:  {"t":"registered"}              host only, room is live
//           {"t":"paired"}                  both, when the viewer joins
//           {"t":"error","reason":"no-room" | "room-busy" |
//                         "code-expired" | "too-many-attempts" |
//                         "room-full" | "bad-code"}
//           {"t":"host-left"}               viewer only
//           {"t":"viewer-left"}             host only
// Everything else (v1 host<->viewer protocol: config, auth, ping/pong,
// mm/md/mu/wh/kd/sk/kc/kf, binary H.264 frames) is forwarded verbatim.
// The viewer still sends {"t":"auth","pin":code} to the host after
// pairing, and the host still verifies it — the relay code check is
// the first gate, the host PIN check is the second.

const CODE_RE = /^\d{6}$/;
const MAX_ROOMS = 50;
const ROOM_TTL_MS = 10 * 60 * 1000; // a code lives 10 minutes, then it expires
const MAX_FAILED_JOINS = 5; // 5 wrong guesses for one code: the code is burned
const MAX_TEXT_BYTES = 64 * 1024; // viewers/hosts only ever send short JSON

export class RelayRoom {
  constructor(state, env) {
    this.state = state;
    this.env = env;
    // code -> { host, viewer, createdAt }
    // host / viewer are { socket, role, code, paired }
    this.rooms = new Map();
    // code -> number of failed joins (guessing protection)
    this.failedJoins = new Map();
  }

  async fetch(request) {
    if (request.headers.get("Upgrade") !== "websocket") {
      return new Response("Expected a WebSocket upgrade", { status: 426 });
    }
    const pair = new WebSocketPair();
    const client = pair[0];
    const server = pair[1];
    server.accept();
    const peer = { socket: server, role: null, code: null, paired: false };
    server.addEventListener("message", (event) => this.onMessage(peer, event));
    server.addEventListener("close", () => this.onClose(peer));
    server.addEventListener("error", () => this.onClose(peer));
    return new Response(null, { status: 101, webSocket: client });
  }

  // --- message handling -------------------------------------------------

  onMessage(peer, event) {
    // Already paired: forward verbatim to the other side, no parsing.
    if (peer.paired) {
      this.forward(peer, event.data);
      return;
    }
    // Not paired yet: the first message must be a short JSON
    // register / join. Anything else (including binary) is dropped.
    if (typeof event.data !== "string") return;
    if (event.data.length > MAX_TEXT_BYTES) {
      this.closePeer(peer, 1009, "message too large");
      return;
    }
    let msg;
    try {
      msg = JSON.parse(event.data);
    } catch {
      return; // not JSON — ignore, stay unpaired
    }
    if (!msg || typeof msg !== "object") return;
    if (msg.role === "host" && msg.t === "register") this.register(peer, msg.code);
    else if (msg.role === "viewer" && msg.t === "join") this.join(peer, msg.code);
    // Any other first message is ignored: no pairing, no video.
  }

  register(peer, code) {
    if (typeof code !== "string" || !CODE_RE.test(code)) {
      this.send(peer, { t: "error", reason: "bad-code" });
      return;
    }
    const existing = this.rooms.get(code);
    if (existing && !this.expired(existing)) {
      this.send(peer, { t: "error", reason: "room-busy" });
      return;
    }
    if (existing) this.rooms.delete(code); // expired room, reclaim the code
    if (this.rooms.size >= MAX_ROOMS) {
      this.send(peer, { t: "error", reason: "room-full" });
      return;
    }
    this.rooms.set(code, { host: peer, viewer: null, createdAt: Date.now() });
    peer.role = "host";
    peer.code = code;
    this.send(peer, { t: "registered" });
  }

  join(peer, code) {
    if (typeof code !== "string" || !CODE_RE.test(code)) {
      this.send(peer, { t: "error", reason: "bad-code" });
      return;
    }
    const room = this.rooms.get(code);
    if (!room) {
      this.failedJoin(peer, code, "no-room");
      return;
    }
    if (this.expired(room)) {
      this.rooms.delete(code);
      this.failedJoin(peer, code, "code-expired");
      return;
    }
    if (room.viewer) {
      this.send(peer, { t: "error", reason: "room-busy" });
      return;
    }
    room.viewer = peer;
    peer.role = "viewer";
    peer.code = code;
    peer.paired = true;
    room.host.paired = true;
    this.failedJoins.delete(code);
    this.send(room.host, { t: "paired" });
    this.send(peer, { t: "paired" });
  }

  // A wrong code is not free: after MAX_FAILED_JOINS wrong guesses
  // for one code, that code is burned and the guesser is told so.
  // The host then has to make a new code (it rotates its PIN too).
  failedJoin(peer, code, reason) {
    const count = (this.failedJoins.get(code) || 0) + 1;
    this.failedJoins.set(code, count);
    if (count >= MAX_FAILED_JOINS) {
      this.failedJoins.delete(code);
      this.send(peer, { t: "error", reason: "too-many-attempts" });
    } else {
      this.send(peer, { t: "error", reason });
    }
  }

  forward(peer, data) {
    const room = peer.code ? this.rooms.get(peer.code) : null;
    if (!room) return;
    const other = peer.role === "host" ? room.viewer : room.host;
    if (!other || !other.socket) return;
    try {
      other.socket.send(data);
    } catch {
      // Peer socket is gone; its close handler cleans the room up.
    }
  }

  // --- disconnects ------------------------------------------------------

  onClose(peer) {
    if (!peer.code) return;
    const room = this.rooms.get(peer.code);
    if (!room) return;
    if (peer.role === "host") {
      // Host left: the session is over. Tell the viewer, delete room.
      if (room.viewer) this.send(room.viewer, { t: "host-left" });
      this.rooms.delete(peer.code);
    } else if (peer.role === "viewer") {
      // Viewer left: the room stays live until it expires or the
      // host leaves, so Charlotte can reconnect with the same code.
      room.viewer = null;
      if (room.host) {
        room.host.paired = false;
        this.send(room.host, { t: "viewer-left" });
      }
    }
    peer.paired = false;
  }

  // --- helpers ----------------------------------------------------------

  expired(room) {
    return Date.now() - room.createdAt > ROOM_TTL_MS;
  }

  send(peer, obj) {
    try {
      peer.socket.send(JSON.stringify(obj));
    } catch {
      // Socket is gone; its close handler cleans up.
    }
  }

  closePeer(peer, code, reason) {
    try {
      peer.socket.close(code, reason);
    } catch {
      // Already closed.
    }
  }
}
