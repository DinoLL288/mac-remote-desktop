// test-relay.mjs — end-to-end test of relay/local-relay.js.
// Spawns the local relay on a scratch port, then drives a fake host
// and a fake viewer through it with Node's built-in WebSocket client.
//   node relay/test-relay.mjs
// Exits 0 when every check passes, 1 with the failing check printed.
// Covers: register, wrong code (no-room), correct join (paired both
// sides), text forwarding host->viewer, binary forwarding host->viewer,
// text forwarding viewer->host, second viewer (room-busy), host
// leaving (viewer gets host-left).

import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import path from "node:path";

const PORT = 18787;
const URL = `ws://127.0.0.1:${PORT}/ws`;
const CODE = "482910";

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

function open(url) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url);
    ws.binaryType = "arraybuffer";
    ws.addEventListener("open", () => resolve(ws));
    ws.addEventListener("error", reject);
  });
}

async function main() {
  const relayPath = path.join(path.dirname(fileURLToPath(import.meta.url)), "local-relay.js");
  const child = spawn(process.execPath, [relayPath], {
    env: { ...process.env, PORT: String(PORT) },
    stdio: "ignore",
  });
  try {
    await new Promise((r) => setTimeout(r, 600));

    // 1. Host registers.
    const host = await open(URL);
    const hostRegistered = waitFor(host, (d) => d === JSON.stringify({ t: "registered" }));
    host.send(JSON.stringify({ t: "register", role: "host", code: CODE }));
    await hostRegistered;
    check("host registers and gets {t:registered}", true);

    // 2. Wrong code is refused, and does not pair anything.
    const wrong = await open(URL);
    const wrongErr = waitFor(wrong, (d) => typeof d === "string" && JSON.parse(d).reason === "no-room");
    wrong.send(JSON.stringify({ t: "join", role: "viewer", code: "000000" }));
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

    // 8. Host leaving tells the viewer.
    const hostLeft = waitFor(viewer, (d) => d === JSON.stringify({ t: "host-left" }));
    host.close();
    await hostLeft;
    check("host leaving sends host-left to viewer", true);
    viewer.close();
  } finally {
    child.kill();
  }
  console.log(failures === 0 ? "ALL RELAY TESTS PASSED" : `${failures} TEST(S) FAILED`);
  process.exit(failures === 0 ? 0 : 1);
}

main().catch((err) => {
  console.error("FAIL test harness error:", err.message);
  process.exit(1);
});
