// mac-remote-relay — Cloudflare Worker entry point.
//
// One Durable Object ("global") holds every room: a room is an
// 8-character room code (XXXX-XXXX), and there is only ever one
// host + one viewer in it. The room code is NOT the PIN — the PIN
// is a separate 6-digit secret checked by the Mac after pairing.
// The Worker itself does no pairing and never sees video — it only
// routes the /ws upgrade to the Durable Object. See room-relay.js.
//
// Deploy: `npx wrangler deploy` from this folder (see README v2).
// The public URL is then https://<name>.<account>.workers.dev/ws
// — that is the URL the Mac host and the public client connect to.
// No URL is hardcoded anywhere in this repo: paste the deployed
// URL into RelayConfig.swift and web/remote.html after deploying.

export { RelayRoom } from "./room-relay.js";

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (url.pathname === "/ws") {
      if (request.headers.get("Upgrade") !== "websocket") {
        return new Response("Expected a WebSocket upgrade", { status: 426 });
      }
      const id = env.RELAY.idFromName("global");
      return env.RELAY.get(id).fetch(request);
    }

    if (url.pathname === "/" || url.pathname === "/health") {
      return new Response(
        JSON.stringify({ ok: true, service: "mac-remote-relay", version: "v2" }),
        { headers: { "Content-Type": "application/json" } }
      );
    }

    return new Response("Not found", { status: 404 });
  },
};
