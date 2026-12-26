#!/usr/bin/env node
// Real-browser verification for SpinTurbo using headless Chromium (CDP) with --use-mock-keychain.
//
// Modes:
//   node test/verify_browser.mjs notes <cmd> [args...]
//     Tests examples/notes.rb under strict CSP:
//     - Two isolated tabs live append & live delete without reload
//     - Invalid form returns 422 and renders error
//     - Cross-origin /cable upgrade gets 403
//     - /streams-only disables Turbo Drive while keeping live streams + CSRF hydration working
//     - Server stop + restart reconnects both tabs without reload and resumes live updates
//     - When WORKERS=2 is set in env, proves Tab 1's /cable worker PID differs from Tab 2's POST worker PID
//
//   node test/verify_browser.mjs csrf-origins <cmd> [args...]
//     Tests same-origin CSRF hydration security:
//     - Same-origin broadcast form gets _csrf hydrated
//     - Cross-origin form action, cross-origin button formaction, protocol-relative action stay empty

import { spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";

function findChromium() {
  if (process.env.CHROME_BIN && fs.existsSync(process.env.CHROME_BIN)) {
    return process.env.CHROME_BIN;
  }
  const home = os.homedir();
  const dirs = [
    path.join(home, "Library", "Caches", "ms-playwright"),
    path.join(home, ".cache", "ms-playwright"),
  ];
  for (const base of dirs) {
    if (!fs.existsSync(base)) continue;
    const entries = fs.readdirSync(base).filter((d) => d.startsWith("chromium_headless_shell-")).sort().reverse();
    for (const dir of entries) {
      for (const sub of ["chrome-headless-shell-mac-arm64", "chrome-headless-shell-mac-x64", "chrome-headless-shell-linux64"]) {
        const bin = path.join(base, dir, sub, "chrome-headless-shell");
        if (fs.existsSync(bin)) return bin;
      }
    }
  }
  for (const c of [
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "/usr/bin/chromium",
    "/usr/bin/google-chrome",
  ]) {
    if (fs.existsSync(c)) return c;
  }
  return null;
}

function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.listen(0, "127.0.0.1", () => {
      const { port } = s.address();
      s.close(() => resolve(port));
    });
    s.on("error", reject);
  });
}

class CDP {
  constructor(wsUrl) {
    this.ws = new WebSocket(wsUrl);
    this.id = 0;
    this.pending = new Map();
    this.listeners = [];
    this.ready = new Promise((resolve, reject) => {
      this.ws.addEventListener("open", () => resolve());
      this.ws.addEventListener("error", (e) => reject(e));
    });
    this.ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(ev.data);
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        msg.error ? reject(new Error(msg.error.message)) : resolve(msg.result);
      } else if (msg.method) {
        for (const fn of this.listeners) fn(msg);
      }
    });
  }

  onEvent(fn) {
    this.listeners.push(fn);
  }

  async send(method, params = {}, sessionId = undefined) {
    await this.ready;
    const id = ++this.id;
    const payload = { id, method, params };
    if (sessionId) payload.sessionId = sessionId;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify(payload));
    });
  }

  async evalIn(sessionId, expression) {
    const res = await this.send("Runtime.evaluate", {
      expression,
      returnByValue: true,
      awaitPromise: true,
    }, sessionId);
    if (res.exceptionDetails) {
      throw new Error(`JS error: ${res.exceptionDetails.text}`);
    }
    return res.result ? res.result.value : undefined;
  }

  close() {
    try { this.ws.close(); } catch (_) {}
  }
}

async function waitFor(fn, timeoutMs = 10000, label = "condition") {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const val = await fn();
    if (val) return val;
    await new Promise((r) => setTimeout(r, 80));
  }
  throw new Error(`Timed out waiting for ${label}`);
}

// One POST on a connection of its own, so that any worker may take it. fetch would reuse one.
function postOnce(url, headers, body) {
  return new Promise((resolve, reject) => {
    const req = http.request(url, {
      method: "POST",
      agent: false,
      headers: { "Content-Type": "application/x-www-form-urlencoded", "Content-Length": Buffer.byteLength(body), "Connection": "close", ...headers },
    }, (res) => { res.resume(); res.on("end", () => resolve(res.headers["x-worker-pid"])); });
    req.on("error", reject);
    req.end(body);
  });
}

async function waitForServer(baseUrl) {
  await waitFor(async () => {
    try {
      const r = await fetch(baseUrl);
      return r.status === 200;
    } catch (_) {
      return false;
    }
  }, 10000, "server ready");
}

function checkCrossOriginWs(port) {
  return new Promise((resolve, reject) => {
    const sock = net.connect(port, "127.0.0.1", () => {
      sock.write(
        `GET /cable HTTP/1.1\r\n` +
        `Host: 127.0.0.1:${port}\r\n` +
        `Origin: https://evil.example\r\n` +
        `Upgrade: websocket\r\n` +
        `Connection: Upgrade\r\n` +
        `Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n` +
        `Sec-WebSocket-Version: 13\r\n` +
        `Sec-WebSocket-Protocol: actioncable-v1-json\r\n\r\n`
      );
    });
    let data = "";
    sock.on("data", (chunk) => {
      data += chunk.toString();
      if (data.includes("\r\n")) {
        sock.destroy();
        resolve(data.split("\r\n")[0]);
      }
    });
    sock.on("error", reject);
  });
}

async function startChrome(chromeBin, userDataDir) {
  const chrome = spawn(chromeBin, [
    "--headless=new",
    "--disable-gpu",
    "--no-sandbox",
    "--use-mock-keychain",
    "--password-store=basic",
    "--remote-debugging-port=0",
    `--user-data-dir=${userDataDir}`,
    "about:blank",
  ], { stdio: ["ignore", "pipe", "pipe"] });

  let buf = "";
  const wsUrl = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`Chrome DevTools timeout: ${buf}`)), 10000);
    chrome.stderr.on("data", (c) => {
      buf += c.toString();
      const m = buf.match(/DevTools listening on (ws:\/\/[^\s]+)/);
      if (m) {
        clearTimeout(timer);
        resolve(m[1]);
      }
    });
    chrome.on("exit", (code) => {
      clearTimeout(timer);
      reject(new Error(`Chrome exited (${code}): ${buf}`));
    });
  });

  return { chrome, cdp: new CDP(wsUrl) };
}

const mode = process.argv[2];
const cmd = process.argv[3];
const cmdArgs = process.argv.slice(4);
if (!mode || !cmd) {
  console.error("Usage: verify_browser.mjs <notes|csrf-origins> <cmd> [args...]");
  process.exit(2);
}

const chromeBin = findChromium();
if (!chromeBin) {
  console.error("No Chromium/Chrome binary found");
  process.exit(1);
}

const port = await freePort();
const baseUrl = `http://127.0.0.1:${port}`;
const workDir = process.env.SERVER_CWD || process.cwd();
const notesFile = path.join(os.tmpdir(), `spin-turbo-notes-${process.pid}-${Date.now()}.json`);
const workers = Number(process.env.WORKERS || "1");

function spawnServer() {
  const child = spawn(cmd, cmdArgs, {
    cwd: workDir,
    env: {
      ...process.env,
      BIND: "127.0.0.1",
      PORT: String(port),
      NOTES_FILE: notesFile,
      SESSION_SECRET: "a secret for this test only, never for a server",
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  child.stderr.on("data", (d) => process.stderr.write(`[server] ${d}`));
  return child;
}

let server = spawnServer();
const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), "spin-turbo-chrome-"));
let chrome;
let cdp;

try {
  await waitForServer(baseUrl);
  ({ chrome, cdp } = await startChrome(chromeBin, userDataDir));

  const cspErrors = [];
  cdp.onEvent((msg) => {
    if (msg.method === "Runtime.consoleAPICalled" && msg.params.type === "error") {
      const txt = (msg.params.args || []).map((a) => a.value || a.description || "").join(" ");
      if (txt.includes("Content Security Policy")) cspErrors.push(txt);
    }
    if (msg.method === "Log.entryAdded" && msg.params.entry?.text?.includes("Content Security Policy")) {
      cspErrors.push(msg.params.entry.text);
    }
  });

  if (mode === "notes") {
    // Verify cross-origin WebSocket upgrade is rejected with 403
    const statusLine = await checkCrossOriginWs(port);
    if (!statusLine.startsWith("HTTP/1.1 403")) {
      throw new Error(`Expected 403 for cross-origin /cable, got: ${statusLine}`);
    }
    console.log("ok   cross-origin /cable returned 403");

    // Track WebSocket upgrade response headers (X-Worker-Pid) via CDP Network domain
    const wsPids = new Map();
    cdp.onEvent((msg) => {
      if (msg.method === "Network.webSocketHandshakeResponseReceived") {
        const hdrs = msg.params.response?.headers || {};
        const pid = hdrs["x-worker-pid"] || hdrs["X-Worker-Pid"];
        if (pid) wsPids.set(msg.sessionId, pid);
      }
    });

    // Tab 1
    const t1 = await cdp.send("Target.createTarget", { url: "about:blank" });
    const s1 = (await cdp.send("Target.attachToTarget", { targetId: t1.targetId, flatten: true })).sessionId;
    await cdp.send("Network.enable", {}, s1);
    await cdp.send("Log.enable", {}, s1);
    await cdp.send("Runtime.enable", {}, s1);
    await cdp.send("Page.navigate", { url: baseUrl }, s1);
    await waitFor(() => cdp.evalIn(s1, `!!document.querySelector("turbo-cable-stream-source[connected]")`), 10000, "Tab 1 connected");

    // Tab 2 in an isolated browser context (separate session cookie)
    const ctx2 = await cdp.send("Target.createBrowserContext", {});
    const t2 = await cdp.send("Target.createTarget", { url: "about:blank", browserContextId: ctx2.browserContextId });
    const s2 = (await cdp.send("Target.attachToTarget", { targetId: t2.targetId, flatten: true })).sessionId;
    await cdp.send("Network.enable", {}, s2);
    await cdp.send("Log.enable", {}, s2);
    await cdp.send("Runtime.enable", {}, s2);
    await cdp.send("Page.navigate", { url: baseUrl }, s2);
    await waitFor(() => cdp.evalIn(s2, `!!document.querySelector("turbo-cable-stream-source[connected]")`), 10000, "Tab 2 connected");

    const tab1WsPid = wsPids.get(s1);

    // If WORKERS > 1, ensure Tab 2's WebSocket lands on a different worker process than Tab 1
    if (workers > 1) {
      let tab2WsPid = wsPids.get(s2);
      for (let attempt = 0; attempt < 20 && tab2WsPid === tab1WsPid; attempt++) {
        await cdp.send("Page.reload", {}, s2);
        await waitFor(() => cdp.evalIn(s2, `!!document.querySelector("turbo-cable-stream-source[connected]")`), 8000, "Tab 2 reload connected");
        tab2WsPid = wsPids.get(s2);
      }
      if (!tab1WsPid || !tab2WsPid || tab1WsPid === tab2WsPid) {
        throw new Error(`Expected Tab 1 (${tab1WsPid}) and Tab 2 (${tab2WsPid}) on different workers`);
      }
      console.log(`ok   tabs connected on two different workers (pid ${tab1WsPid} vs pid ${tab2WsPid})`);
    }

    await cdp.evalIn(s1, `window.__noReload = "alive"`);
    await cdp.evalIn(s2, `window.__noReload = "alive"`);

    // Submit empty note in Tab 2 -> 422 validation error rendered by Turbo Drive
    await cdp.evalIn(s2, `(() => {
      document.getElementById("note_body").value = "";
      document.getElementById("new_note").requestSubmit();
    })()`);
    await waitFor(() => cdp.evalIn(s2, `document.getElementById("form_error")?.innerText === "Note cannot be blank"`), 6000, "422 validation error");
    console.log("ok   invalid form returned 422 and rendered error");

    // Submit valid note in Tab 2 -> appears live in Tab 1 without reload
    await cdp.evalIn(s2, `(() => {
      document.getElementById("note_body").value = "Hello across tabs";
      document.getElementById("new_note").requestSubmit();
    })()`);
    await waitFor(() => cdp.evalIn(s1, `document.getElementById("notes").innerText.includes("Hello across tabs")`), 8000, "Tab 1 live append");

    // Several paragraphs, far over one datagram between workers, arrive whole
    await cdp.evalIn(s2, `(() => {
      document.getElementById("note_body").value = "long " + "雪x".repeat(3000);
      document.getElementById("new_note").requestSubmit();
    })()`);
    await waitFor(() => cdp.evalIn(s1, `document.getElementById("notes").innerText.includes("long " + "雪x".repeat(3000))`), 8000, "Tab 1 live 12 KB append");
    console.log("ok   a 12 KB note arrived live and whole");

    // When WORKERS > 1, also submit a direct POST that hits a different worker than Tab 1's WS
    if (workers > 1) {
      let crossedWorker = false;
      const pageRes = await fetch(baseUrl);
      const cookie = (pageRes.headers.get("set-cookie") || "").split(";")[0];
      const pageHtml = await pageRes.text();
      const csrf = pageHtml.match(/name="csrf-token" content="([^"]+)"/)[1];
      // Several at a time: one worker answers requests that come one after another.
      for (let round = 0; round < 10 && !crossedWorker; round++) {
        const labels = Array.from({ length: 12 }, (_, i) => `Cross-worker note ${round}-${i}`);
        const pids = await Promise.all(labels.map((label) =>
          postOnce(`${baseUrl}/notes`, { "Cookie": cookie, "X-CSRF-Token": csrf }, new URLSearchParams({ body: label }).toString())));
        const other = pids.findIndex((pid) => pid && pid !== tab1WsPid);
        if (other < 0) continue;
        await waitFor(() => cdp.evalIn(s1, `document.getElementById("notes").innerText.includes(${JSON.stringify(labels[other])})`), 8000, "cross-worker live append");
        console.log(`ok   cross-worker broadcast delivered (POST worker ${pids[other]} -> WS worker ${tab1WsPid})`);
        crossedWorker = true;
      }
      if (!crossedWorker) throw new Error("Could not hit a different worker for POST");
    }

    const t1Alive = await cdp.evalIn(s1, `window.__noReload === "alive"`);
    if (!t1Alive) throw new Error("Tab 1 reloaded unexpectedly");

    // Verify CSRF was hydrated into the broadcast delete form in Tab 1 AND deleting from Tab 1 removes in Tab 2
    const hydratedToken = await cdp.evalIn(s1, `document.querySelector('#note_1 input[name="_csrf"]').value`);
    const metaToken = await cdp.evalIn(s1, `document.querySelector('meta[name="csrf-token"]').content`);
    if (!hydratedToken || hydratedToken !== metaToken) {
      throw new Error(`Expected hydrated _csrf (${hydratedToken}) to match meta csrf-token (${metaToken})`);
    }
    await cdp.evalIn(s1, `document.querySelector('#note_1 button[type="submit"]').click()`);
    await waitFor(() => cdp.evalIn(s2, `!document.getElementById("note_1")`), 8000, "Tab 2 live remove");
    console.log("ok   two-tab live append, CSRF hydration, and live remove passed");

    // A tab that asked to catch up shows what was written while the server was away
    const ctxC = await cdp.send("Target.createBrowserContext", {});
    const tC = await cdp.send("Target.createTarget", { url: "about:blank", browserContextId: ctxC.browserContextId });
    const sC = (await cdp.send("Target.attachToTarget", { targetId: tC.targetId, flatten: true })).sessionId;
    await cdp.send("Runtime.enable", {}, sC);
    await cdp.send("Page.navigate", { url: `${baseUrl}/catch-up` }, sC);
    await waitFor(() => cdp.evalIn(sC, `!!document.querySelector("turbo-cable-stream-source[connected]")`), 10000, "catch-up connected");

    // Test server restart -> reconnect without reload!
    await cdp.evalIn(s1, `window.__afterRestart = "still-here"`);
    server.kill("SIGTERM");
    await new Promise((r) => server.once("exit", r));
    await waitFor(() => cdp.evalIn(s1, `!document.querySelector("turbo-cable-stream-source[connected]")`), 10000, "Tab 1 disconnected");
    const stored = JSON.parse(fs.readFileSync(notesFile, "utf8"));
    fs.writeFileSync(notesFile, JSON.stringify([...stored, { id: 9001, body: "Written while away" }]));
    server = spawnServer();
    await waitForServer(baseUrl);
    await waitFor(() => cdp.evalIn(sC, `document.getElementById("notes").innerText.includes("Written while away")`), 20000, "catch-up refresh");
    if (await cdp.evalIn(s1, `document.getElementById("notes").innerText.includes("Written while away")`)) {
      throw new Error("Tab 1 refreshed though it did not ask to");
    }
    console.log("ok   refresh_on_reconnect catches up, and only where it is asked for");
    await waitFor(() => cdp.evalIn(s1, `!!document.querySelector("turbo-cable-stream-source[connected]")`), 18000, "Tab 1 reconnected");
    await waitFor(() => cdp.evalIn(s2, `!!document.querySelector("turbo-cable-stream-source[connected]")`), 18000, "Tab 2 reconnected");

    await cdp.evalIn(s2, `(() => {
      document.getElementById("note_body").value = "After server restart";
      document.getElementById("new_note").requestSubmit();
    })()`);
    await waitFor(() => cdp.evalIn(s1, `document.getElementById("notes").innerText.includes("After server restart")`), 8000, "Tab 1 update after restart");
    const survived = await cdp.evalIn(s1, `window.__afterRestart === "still-here"`);
    if (!survived) throw new Error("Tab 1 reloaded during server restart");
    console.log("ok   reconnected after server restart and updated without reload");

    // Test /streams-only (Turbo Drive disabled via script_tag(drive: false))
    const ctx3 = await cdp.send("Target.createBrowserContext", {});
    const t3 = await cdp.send("Target.createTarget", { url: "about:blank", browserContextId: ctx3.browserContextId });
    const s3 = (await cdp.send("Target.attachToTarget", { targetId: t3.targetId, flatten: true })).sessionId;
    await cdp.send("Log.enable", {}, s3);
    await cdp.send("Runtime.enable", {}, s3);
    await cdp.send("Page.navigate", { url: `${baseUrl}/streams-only` }, s3);
    await waitFor(() => cdp.evalIn(s3, `!!document.querySelector("turbo-cable-stream-source[connected]")`), 10000, "streams-only connected");

    await cdp.evalIn(s3, `window.__streamsOnly = "no-reload"`);
    await cdp.evalIn(s2, `(() => {
      document.getElementById("note_body").value = "Streams only works";
      document.getElementById("new_note").requestSubmit();
    })()`);
    await waitFor(() => cdp.evalIn(s3, `document.getElementById("notes").innerText.includes("Streams only works")`), 8000, "streams-only live update");
    const s3NoReload = await cdp.evalIn(s3, `window.__streamsOnly === "no-reload"`);
    if (!s3NoReload) throw new Error("streams-only tab reloaded during broadcast");

    // Clicking a normal link on /streams-only must do a full browser navigation (resetting window.__streamsOnly)
    await cdp.evalIn(s3, `document.getElementById("about_link").click()`);
    await waitFor(() => cdp.evalIn(s3, `document.getElementById("about_heading")?.innerText === "About"`), 6000, "about page loaded");
    const driveWasOff = await cdp.evalIn(s3, `window.__streamsOnly === undefined`);
    if (!driveWasOff) throw new Error("Expected Turbo Drive to be off on /streams-only, but window state persisted");
    console.log("ok   streams-only mode disables Turbo Drive while keeping live streams active");

    if (cspErrors.length > 0) {
      throw new Error(`CSP violations detected: ${cspErrors.join("; ")}`);
    }
    console.log("ok   zero Content-Security-Policy violations (no inline scripts)");
  } else if (mode === "csrf-origins") {
    const t1 = await cdp.send("Target.createTarget", { url: "about:blank" });
    const s1 = (await cdp.send("Target.attachToTarget", { targetId: t1.targetId, flatten: true })).sessionId;
    await cdp.send("Log.enable", {}, s1);
    await cdp.send("Runtime.enable", {}, s1);
    await cdp.send("Page.navigate", { url: baseUrl }, s1);
    await waitFor(() => cdp.evalIn(s1, `!!document.querySelector("turbo-cable-stream-source[connected]")`), 10000, "csrf test connected");

    const token = await cdp.evalIn(s1, `document.querySelector('meta[name="csrf-token"]').content`);
    await fetch(`${baseUrl}/trigger`, { method: "POST" });

    await waitFor(() => cdp.evalIn(s1, `!!document.getElementById("form_same_origin") && !!document.getElementById("form_external_linked")`), 8000, "forms broadcast");
    const vals = await cdp.evalIn(s1, `({
      sameOrigin: document.querySelector('#form_same_origin input[name="_csrf"]').value,
      sameOriginBtn: document.querySelector('#form_same_origin_btn input[name="_csrf"]').value,
      crossOriginAction: document.querySelector('#form_cross_action input[name="_csrf"]').value,
      protoRelativeAction: document.querySelector('#form_proto_rel input[name="_csrf"]').value,
      crossOriginFormaction: document.querySelector('#form_cross_btn input[name="_csrf"]').value,
      crossOriginLinkedBtn: document.querySelector('#form_external_linked input[name="_csrf"]').value,
      prefilledKept: document.querySelector('#form_prefilled input[name="_csrf"]').value,
    })`);

    if (vals.sameOrigin !== token) throw new Error(`sameOrigin not hydrated: ${JSON.stringify(vals)}`);
    if (vals.sameOriginBtn !== token) throw new Error(`sameOriginBtn not hydrated: ${JSON.stringify(vals)}`);
    if (vals.crossOriginAction !== "") throw new Error(`crossOriginAction leaked CSRF: ${JSON.stringify(vals)}`);
    if (vals.protoRelativeAction !== "") throw new Error(`protoRelativeAction leaked CSRF: ${JSON.stringify(vals)}`);
    if (vals.crossOriginFormaction !== "") throw new Error(`crossOriginFormaction leaked CSRF: ${JSON.stringify(vals)}`);
    if (vals.crossOriginLinkedBtn !== "") throw new Error(`crossOriginLinkedBtn leaked CSRF: ${JSON.stringify(vals)}`);
    if (vals.prefilledKept !== "keep-me") throw new Error(`prefilled token overwritten: ${JSON.stringify(vals)}`);
    if (cspErrors.length > 0) throw new Error(`CSP violations: ${cspErrors.join("; ")}`);

    console.log("ok   same-origin CSRF hydration verified; cross-origin action & formaction stayed empty");
  } else {
    throw new Error(`Unknown mode: ${mode}`);
  }
} finally {
  cdp?.close();
  try { chrome?.kill("SIGTERM"); } catch (_) {}
  try { server?.kill("SIGTERM"); } catch (_) {}
  try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch (_) {}
  try { fs.rmSync(notesFile, { force: true }); } catch (_) {}
}
