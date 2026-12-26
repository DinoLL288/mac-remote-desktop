// test-relay.mjs — end-to-end test of relay/local-relay.js.
// Spawns the local relay on scratch ports, then drives fake hosts
// and fake viewers through it with Node's built-in WebSocket client.
//   node relay/test-relay.mjs
// Exits 0 when every check passes, 1 with the failing check printed.
//
// Relay A (port 18787) — the happy path + abuse cases that must not
// break the room: register, wrong code (no-room), correct join
// (paired both sides), text forwarding host->viewer, binary
// forwarding host->viewer, text forwarding viewer->host, second
// viewer (room-busy), viewer leaving (host gets viewer-left, room
// reusable), double register on one socket (already-registered),
// host leaving (viewer gets host-left AND its socket is closed).
//
// Relay B (port 18788) — rate limiting, on a fresh relay so the
// per-IP counters from relay A cannot leak into it: 3 registrations
// per IP are allowed, the 4th is rate-limited; then 5 wrong joins
// from one IP get too-many-attempts and the socket is closed, and
// a correct join from the same (now blocked) IP is refused too.
// Note the 60 s IP block: relay B's checks run last, after the
// main flow, so nothing after them needs that IP again.

import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import path from "node:path";

const CODE = "7KQ2-M4P9"; // valid room code (8 chars, XXXX-XXXX)
const CODE2 = "ABCD-EFGH";
const CODE3 = "JKLM-NPQR";

let failures = 0;
function check(name, ok, extra = "") {
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${extra ? ` — ${extra}` : ""}`);
  if (!ok) failures++;
}

function waitFor(ws, predicate, timeoutMs = 3000) {
  return new Promise((resolve, reject) => {
    const seen = [];
    const timer = setTimeout(() => reject(new Error(`timeout waiting, saw: ${JSON.stringify(seen)}`)), timeoutMs);
    ws.addEventListener("message", (event) => {
      seen.push(typeof event.data === "string" ? event.data : `[binary ${event.data.byteLength}B]`);
      if (predicate(event.data)) {
        clearTimeout(timer);
        resolve(event.data);
      }
    });
  });
}

function waitClose(ws, timeoutMs = 3000) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("timeout waiting for close")), timeoutMs);
    ws.addEventListener("close", () => { clearTimeout(timer); resolve(true); });
  });
}

function open(url) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url);
    ws.binaryType = "arraybuffer";
    ws.addEventListener("open", () => resolve(ws));
    ws.addEventListener("error", reject);
  });
}

function startRelay(port) {
  const relayPath = path.join(path.dirname(fileURLToPath(import.meta.url)), "local-relay.js");
  const child = spawn(process.execPath, [relayPath], {
    env: { ...process.env, PORT: String(port) },
    stdio: "ignore",
  });
  return child;
}

async function mainA() {
  const PORT = 18787;
  const URL = `ws://127.0.0.1:${PORT}/ws`;
  const child = startRelay(PORT);
  try {
    await new Promise((r) => setTimeout(r, 600));

    // 1. Host registers with a room code (not a PIN).
    const host = await open(URL);
    const hostRegistered = waitFor(host, (d) => d === JSON.stringify({ t: "registered", code: "7KQ2M4P9" }));
    host.send(JSON.stringify({ t: "register", role: "host", code: CODE }));
    await hostRegistered;
    check("host registers with room code and gets {t:registered}", true);

    // 2. Wrong code is refused, and does not pair anything.
    const wrong = await open(URL);
    const wrongErr = waitFor(wrong, (d) => typeof d === "string" && JSON.parse(d).reason === "no-room");
    wrong.send(JSON.stringify({ t: "join", role: "viewer", code: "ZZZZ-YYYY" }));
    await wrongErr;
    check("viewer with wrong code gets no-room", true);
    wrong.close();

    // 3. Correct join pairs both sides.
    const viewer = await open(URL);
    const hostPaired = waitFor(host, (d) => d === JSON.stringify({ t: "paired" }));
    const viewerPaired = waitFor(viewer, (d) => d === JSON.stringify({ t: "paired" }));
    viewer.send(JSON.stringify({ t: "join", role: "viewer", code: CODE }));
    await Promise.all([hostPaired, viewerPaired]);
    check("correct join pairs host and viewer", true);

    // 4. Text host -> viewer, verbatim.
    const cfg = JSON.stringify({ t: "config", codec: "avc1.640028", w: 2560, h: 1440 });
    const viewerGotCfg = waitFor(viewer, (d) => d === cfg);
    host.send(cfg);
    await viewerGotCfg;
    check("text frame host->viewer forwarded verbatim", true);

    // 5. Binary host -> viewer, verbatim.
    const frame = new Uint8Array([0, 0, 0, 1, 0x65, 1, 2, 3, 4, 5]);
    const viewerGotFrame = waitFor(viewer, (d) => {
      if (typeof d === "string") return false;
      const got = new Uint8Array(d);
      return got.length === frame.length && got.every((b, i) => b === frame[i]);
    });
    host.send(frame);
    await viewerGotFrame;
    check("binary frame host->viewer forwarded verbatim", true);

    // 6. Text viewer -> host, verbatim.
    const input = JSON.stringify({ t: "mm", x: 0.5, y: 0.25 });
    const hostGotInput = waitFor(host, (d) => d === input);
    viewer.send(input);
    await hostGotInput;
    check("text frame viewer->host forwarded verbatim", true);

    // 7. A second viewer is refused while one is paired.
    const second = await open(URL);
    const busy = waitFor(second, (d) => typeof d === "string" && JSON.parse(d).reason === "room-busy");
    second.send(JSON.stringify({ t: "join", role: "viewer", code: CODE }));
    await busy;
    check("second viewer gets room-busy", true);
    second.close();

    // 8. Viewer leaving: host is told, room stays reusable.
    const viewerLeft = waitFor(host, (d) => d === JSON.stringify({ t: "viewer-left" }));
    viewer.close();
    await viewerLeft;
    check("viewer leaving sends viewer-left to host", true);
    const viewer2 = await open(URL);
    const hostPaired2 = waitFor(host, (d) => d === JSON.stringify({ t: "paired" }));
    const viewer2Paired = waitFor(viewer2, (d) => d === JSON.stringify({ t: "paired" }));
    viewer2.send(JSON.stringify({ t: "join", role: "viewer", code: CODE }));
    await Promise.all([hostPaired2, viewer2Paired]);
    check("room is reusable after viewer leaves (same code re-joins)", true);

    // 9. Double register on one socket is rejected, room untouched.
    const greedy = await open(URL);
    const greedyRegistered = waitFor(greedy, (d) => d === JSON.stringify({ t: "registered", code: "ABCDEFGH" }));
    greedy.send(JSON.stringify({ t: "register", role: "host", code: CODE2 }));
    await greedyRegistered;
    const already = waitFor(greedy, (d) => typeof d === "string" && JSON.parse(d).reason === "already-registered");
    greedy.send(JSON.stringify({ t: "register", role: "host", code: CODE3 }));
    await already;
    check("second register on same socket gets already-registered", true);
    // The original room still works: viewer2 can still talk to host.
    const hostGotPing = waitFor(host, (d) => d === JSON.stringify({ t: "ping", ms: 1 }));
    viewer2.send(JSON.stringify({ t: "ping", ms: 1 }));
    await hostGotPing;
    check("original room still forwards after double-register attempt", true);
    greedy.close();

    // 10. Host leaving tells the viewer AND closes its socket.
    const hostLeft = waitFor(viewer2, (d) => d === JSON.stringify({ t: "host-left" }));
    const viewerClosed = waitClose(viewer2);
    host.close();
    await hostLeft;
    check("host leaving sends host-left to viewer", true);
    await viewerClosed;
    check("viewer socket is closed after host-left (cannot act stale)", true);
  } finally {
    child.kill();
  }
}

async function mainB() {
  const PORT = 18788;
  const URL = `ws://127.0.0.1:${PORT}/ws`;
  const child = startRelay(PORT);
  try {
    await new Promise((r) => setTimeout(r, 600));

    // 11. Registration rate limit: 3 per IP allowed, 4th refused.
    const regs = [];
    for (const code of [CODE, CODE2, CODE3]) {
      const s = await open(URL);
      regs.push(s);
      const ok = waitFor(s, (d) => d === JSON.stringify({ t: "registered", code: code.replace(/-/g, "") }));
      s.send(JSON.stringify({ t: "register", role: "host", code }));
      await ok;
    }
    check("3 registrations from one IP are allowed", true);
    const fourth = await open(URL);
    const limited = waitFor(fourth, (d) => typeof d === "string" && JSON.parse(d).reason === "rate-limited");
    fourth.send(JSON.stringify({ t: "register", role: "host", code: "WXYZ-2345" }));
    await limited;
    check("4th registration from one IP gets rate-limited", true);
    fourth.close();

    // 12. Failed-join rate limit: 5 wrong guesses from one IP.
    // (1 wrong guess already happened on relay A, but relay B is a
    // fresh process with fresh per-IP counters.)
    let lastWrong = null;
    for (let i = 0; i < 5; i++) {
      const s = await open(URL);
      const code = `ZZZ${String.fromCharCode(65 + i)}-YYYY`; // valid format, no such room
      if (i < 4) {
        const err = waitFor(s, (d) => typeof d === "string" && JSON.parse(d).reason === "no-room");
        s.send(JSON.stringify({ t: "join", role: "viewer", code }));
        await err;
        s.close();
      } else {
        const err = waitFor(s, (d) => typeof d === "string" && JSON.parse(d).reason === "too-many-attempts");
        const closed = waitClose(s);
        s.send(JSON.stringify({ t: "join", role: "viewer", code }));
        await err;
        lastWrong = s;
        await closed;
      }
    }
    check("5th wrong join from one IP gets too-many-attempts and socket closes", true);

    // 13. The blocked IP cannot join even with the right code.
    const blocked = await open(URL);
    const blockedErr = waitFor(blocked, (d) => typeof d === "string" && JSON.parse(d).reason === "too-many-attempts");
    blocked.send(JSON.stringify({ t: "join", role: "viewer", code: CODE }));
    await blockedErr;
    check("blocked IP cannot join even with the correct code", true);
    blocked.close();
    for (const s of regs) s.close();
  } finally {
    child.kill();
  }
}

async function main() {
  await mainA();
  await mainB();
  console.log(failures === 0 ? "ALL RELAY TESTS PASSED" : `${failures} TEST(S) FAILED`);
  process.exit(failures === 0 ? 0 : 1);
}

main().catch((err) => {
  console.error("FAIL test harness error:", err.message);
  process.exit(1);
});
