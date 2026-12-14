// Plays the same fight on native Hologram.DB and on the SQLite adapter, and writes what each cost. The
// "together" mode is native with every request in one transaction.
//
//   node game_profile.js <out dir> [--seconds 30] [--rounds 3] [--video] [--modes native,together,sqlite]
//
// With --video the fight is also recorded, which costs the browser time, so timings come from runs without.
const fs = require("fs");
const path = require("path");
const os = require("os");
const { execFileSync, spawn } = require("child_process");
const puppeteer = require("puppeteer-core");
const { startServer, stopServer, sleep } = require("./lib");

const args = process.argv.slice(2);
const opt = (name, value) => (args.includes(`--${name}`) ? args[args.indexOf(`--${name}`) + 1] : value);
const OUT = path.resolve(args[0] || ".");
const SECONDS = +opt("seconds", 30), ROUNDS = +opt("rounds", 3), VIDEO = args.includes("--video");
const MODES = opt("modes", "native,together,sqlite").split(",");
const CHROME = process.env.CHROME || "C:/Program Files/Google/Chrome/Application/chrome.exe";
const PSQL = process.env.PSQL || "C:/Program Files/PostgreSQL/17/bin/psql.exe";
// The app's own dev settings.
const devConfig = fs.readFileSync(path.join(__dirname, "../../config/dev.exs"), "utf8");
const setting = (name) => devConfig.match(new RegExp(`^\\s*${name}: "([^"]*)"`, "m"))[1];
const FPS = 30;

// Frames come when the page draws, so each is held until the next one is due.
async function record(page, file) {
  const ffmpeg = spawn("ffmpeg", ["-y", "-loglevel", "error", "-f", "image2pipe", "-framerate", String(FPS), "-c:v", "mjpeg", "-i", "-", "-c:v", "libx264", "-preset", "veryfast", "-crf", "26", "-pix_fmt", "yuv420p", "-movflags", "+faststart", file]);
  ffmpeg.stderr.on("data", (d) => console.log("ffmpeg: " + d));
  const cdp = await page.createCDPSession();
  let latest = null, written = 0;
  cdp.on("Page.screencastFrame", (f) => { latest = Buffer.from(f.data, "base64"); cdp.send("Page.screencastFrameAck", { sessionId: f.sessionId }).catch(() => {}); });
  await cdp.send("Page.startScreencast", { format: "jpeg", quality: 80, maxWidth: 1280, maxHeight: 720, everyNthFrame: 1 });
  const began = Date.now();
  const timer = setInterval(() => {
    if (!latest) return;
    for (const due = Math.floor(((Date.now() - began) / 1000) * FPS); written < due; written++) ffmpeg.stdin.write(latest);
  }, 1000 / FPS);
  return async () => {
    clearInterval(timer);
    await cdp.send("Page.stopScreencast").catch(() => {});
    ffmpeg.stdin.end();
    await new Promise((r) => ffmpeg.on("close", r));
  };
}

async function play(mode, round, server) {
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-"));
  const browser = await puppeteer.launch({ executablePath: CHROME, headless: true, userDataDir: profile, args: ["--no-first-run", "--window-size=1280,720"], defaultViewport: { width: 1280, height: 720 } });
  try {
    const page = await browser.newPage(), errors = [];
    page.on("pageerror", (e) => errors.push(e.message));
    page.on("console", (m) => m.type() === "error" && errors.push(m.text()));
    await page.goto(server.base + "/game");
    await page.evaluate((seconds, together) => { localStorage.setItem("game", JSON.stringify({ auto: true, invincible: true, seconds, together })); }, SECONDS, mode === "together");
    await page.waitForSelector("#enter");
    await sleep(1500);
    await page.click("#enter");
    await page.waitForSelector("#start", { timeout: 20000 });
    await sleep(1500);
    const stop = VIDEO ? await record(page, path.join(OUT, `${mode}.mp4`)) : null;
    await page.evaluate(() => performance.setResourceTimingBufferSize(20000));
    const before = counters();
    await page.click("#start");
    // A fight that can't be saved in time goes on saving after it's over. Give up on it after three minutes.
    await page.waitForFunction(() => window.__game?.summary, { timeout: (SECONDS + 180) * 1000, polling: 250 }).catch(() => errors.push("not saved within three minutes"));
    if (stop) { await sleep(2000); await stop(); }
    await sleep(1500);
    const after = counters();
    const result = await page.evaluate(() => {
      const g = window.__game;
      const { mode, step, kills, shots, gemsPicked, playedMs, drainedMs, landedMs, requests, timeline, frames, summary } = g;
      const http = performance.getEntriesByType("resource").filter((e) => e.name.includes("/hologram/command")).map((e) => [e.startTime - g.startedAt, e.duration]);
      return { mode, step, kills, shots, gemsPicked, playedMs, drainedMs, landedMs, requests, timeline, frames, summary, http, unsaved: g.queue.length - g.head };
    });
    const postgres = Object.fromEntries(Object.keys(after).map((k) => [k, after[k] - before[k]]));
    return { ...result, postgres, name: mode, round, seconds: SECONDS, errors };
  } finally {
    await browser.close().catch(() => {});
    await sleep(500);
    try { fs.rmSync(profile, { recursive: true, force: true }); } catch {}
  }
}

// What PostgreSQL counted, for the whole server in the case of its log. Nothing else runs on it.
function counters() {
  const sql = "SELECT pg_stat_clear_snapshot(); SELECT xact_commit, tup_inserted + tup_updated + tup_deleted, tup_fetched, (SELECT wal_bytes FROM pg_stat_wal) FROM pg_stat_database WHERE datname = 'hologram_app_db_adapter_dev'";
  const out = execFileSync(PSQL, ["-U", setting("username"), "-h", "localhost", "-d", "postgres", "-At", "-c", sql], { env: { ...process.env, PGPASSWORD: setting("password") } }).toString();
  const [commits, written, fetched, walBytes] = out.trim().split("\n").pop().split("|").map(Number);
  return { commits, written, fetched, walBytes };
}

const at = (sorted, q) => sorted.length ? sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * q))] : 0;

(async () => {
  fs.mkdirSync(OUT, { recursive: true });
  const runs = [];
  // Each round starts its own server, and the order turns around, so neither mode always goes first.
  for (let round = 1; round <= ROUNDS; round++) {
    for (const mode of round % 2 ? MODES : [...MODES].reverse()) {
      const server = await startServer(4100, { HOLOGRAM_DB_PASSTHROUGH: mode === "sqlite" ? "false" : "true" });
      try {
        const run = await play(mode, round, server);
        run.serverErrors = server.log.join("").split("\n").filter((l) => /\[error\]/.test(l)).slice(0, 5);
        runs.push(run);
        const ms = run.requests.map((r) => r.ms).sort((a, b) => a - b), fr = [...run.frames].sort((a, b) => a - b);
        console.log(`${mode} ${round}: kills ${run.kills}, requests ${ms.length}, answer p50 ${at(ms, 0.5).toFixed(0)} p95 ${at(ms, 0.95).toFixed(0)} ms, frame p50 ${at(fr, 0.5).toFixed(1)} p99 ${at(fr, 0.99).toFixed(1)} ms, played ${(run.playedMs / 1000).toFixed(1)} s, saved ${(run.drainedMs / 1000).toFixed(1)} s, landed ${(run.landedMs / 1000).toFixed(1)} s, postgres ${JSON.stringify(run.postgres)}, summary ${JSON.stringify(run.summary)}, errors ${JSON.stringify([...run.errors, ...run.serverErrors]).slice(0, 600)}`);
      } finally { stopServer(server); await sleep(1500); }
    }
  }
  if (!VIDEO) fs.writeFileSync(path.join(OUT, "results.json"), JSON.stringify(runs));
})().catch((e) => { console.error(e); process.exitCode = 1; });
