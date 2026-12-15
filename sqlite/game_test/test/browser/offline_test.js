// Hologram's offline-first side, with the connection between browser and server really cut: the browser
// reaches the server through a proxy here, which closes its sockets, swallows answers or goes silent.
//
//   node offline_test.js <true|false> [results.json] [fight|notes]      true is native, false the SQLite adapter
const fs = require("fs"), os = require("os"), path = require("path"), net = require("net");
const { execFileSync } = require("child_process");
const t = require("./lib");

const MODE = process.argv[2] || "true", OUT = process.argv[3], ONLY = process.argv[4];
const PSQL = process.env.PSQL || "C:/Program Files/PostgreSQL/17/bin/psql.exe";
// The app's own dev settings.
const devConfig = fs.readFileSync(path.join(__dirname, "../../config/dev.exs"), "utf8");
const setting = (name) => devConfig.match(new RegExp(`^\\s*${name}: "([^"]*)"`, "m"))[1];
const sql = (query) => execFileSync(PSQL, ["-U", setting("username"), "-h", "localhost", "-d", "hologram_app_db_adapter_dev", "-At", "-c", query], { env: { ...process.env, PGPASSWORD: setting("password") } }).toString().trim();

// Hologram's ids are 22 base62 digits, and PostgreSQL's copy is a UUID.
const DIGITS = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
const uuid = (id) => [...id].reduce((n, d) => n * 62n + BigInt(DIGITS.indexOf(d)), 0n).toString(16).padStart(32, "0").replace(/(.{8})(.{4})(.{4})(.{4})/, "$1-$2-$3-$4-");

// The cable between browser and server.
function cable(port, to) {
  const pairs = new Set();
  const c = { up: true, silent: false, cuts: 0, swallow: 0, swallowed: 0, halve: 0, halved: 0 };
  const server = net.createServer((near) => {
    near.on("error", () => {});
    if (!c.up) return near.resetAndDestroy();
    const far = net.connect(to, "localhost"), pair = { near, far, losing: false };
    pairs.add(pair);
    const end = () => { pairs.delete(pair); near.destroy(); far.destroy(); };
    for (const s of [near, far]) { s.on("error", end); s.on("close", end); }
    near.on("data", (d) => {
      if (c.silent) return;
      if (d.includes("POST /hologram/write")) {
        // Only the start of the request gets through.
        if (c.halve > 0) { c.halve--; c.halved++; far.write(d.subarray(0, Math.floor(d.length / 2))); setTimeout(end, 20); return; }
        // The server gets all of it, and the browser no answer.
        if (c.swallow > 0) { c.swallow--; pair.losing = true; }
      }
      far.write(d);
    });
    far.on("data", (d) => {
      if (c.silent) return;
      if (pair.losing) { c.swallowed++; end(); return; }
      near.write(d);
    });
  });
  const drop = () => { for (const p of [...pairs]) { p.near.resetAndDestroy(); p.far.destroy(); } };
  c.cut = () => { c.up = false; c.cuts++; drop(); };
  c.join = () => { c.up = true; };
  // What was open while it was silent lacks bytes, so it can't go on afterwards.
  c.hush = () => { c.silent = true; c.cuts++; };
  c.speak = () => { c.silent = false; drop(); };
  c.close = () => { drop(); server.close(); };
  return new Promise((r) => server.listen(port, () => r(c)));
}

const measured = {};
const env = { HOLOGRAM_DB_PASSTHROUGH: MODE, HOLOGRAM_DB_TELEMETRY: "off" };
const dir = () => fs.mkdtempSync(path.join(os.tmpdir(), "holo-"));
const since = (at) => Math.round(performance.now() - at);
// Other tests leave notes that everyone can see, which don't count here.
let others = [];
const own = async (p) => (await t.notes(p)).filter((n) => !others.includes(n.title));
const titles = async (p) => (await own(p)).map((n) => n.title).sort().join();
const times = async (p, title) => (await t.notes(p)).filter((n) => n.title === title).length;

async function notes(s, c, browsers, base) {
  // A row one side deleted must not come back, so every step looks for them.
  const back = [];
  const step = async (name, ok, extra) => {
    t.check(name, ok, extra);
    for (const [who, page] of [["own", p], ["other", q]]) for (const title of ["two", "three"])
      if (!name.startsWith("cut: ") && !back.some((x) => x.startsWith(`${title} in the ${who}`)) && (await t.has(page, title))) back.push(`${title} in the ${who} browser, seen after "${name}"`);
  };
  const u = "off" + Date.now().toString(36);
  const b = await t.launch(dir()), b2 = await t.launch(dir());
  browsers.push(b, b2);
  let p = await t.open(b, base);
  // The other browser has a connection of its own, which is never cut.
  const q = await t.open(b2, s.base);
  await t.login(p, u);
  await t.login(q, u);
  await t.sleep(1000);
  others = (await t.notes(q)).map((n) => n.title);
  for (const title of ["one", "two", "three", "liked"]) { await t.add(p, "browser", title); await t.until(() => t.has(q, title)); }

  c.cut();
  let at = performance.now();
  await t.add(p, "browser", "made offline");
  await t.until(() => t.has(p, "made offline"));
  await t.click(p, "one", "edit");
  await t.click(p, "two", "delete");
  await step("cut: create, edit and delete show at once", await t.until(async () => (await t.note(p, "one")).body === "edited in browser" && !(await t.has(p, "two")), 3000), `in ${since(at)} ms`);
  await t.add(q, "browser", "made by the other");
  await t.click(q, "three", "server-delete");
  await t.click(q, "liked", "like");
  await t.click(p, "liked", "like");
  await t.sleep(5000);
  await step("cut: neither side has the other's changes", !(await t.has(q, "made offline")) && (await t.has(q, "two")) && !(await t.has(p, "made by the other")) && (await t.has(p, "three")));
  c.join(); at = performance.now();
  await step("joined: both sides have each other's changes", await t.until(async () => { const a = await titles(p), z = await titles(q); return a === z && a === "liked,made by the other,made offline,one"; }, 40000), `in ${(measured.catchUpMs = since(at))} ms`);
  await step("joined: likes from both sides are added up", await t.until(async () => (await t.note(p, "liked")).likes === 2 && (await t.note(q, "liked")).likes === 2));
  await step("joined: the edit made offline arrived", await t.until(async () => (await t.note(q, "one")).body === "edited in browser"));

  c.swallowed = c.halved = 0;
  c.swallow = 3;
  await t.click(p, "one", "like");
  await t.until(() => c.swallowed === 3, 30000);
  await t.until(async () => (await t.note(q, "one")).likes === 1, 30000);
  await t.sleep(3000);
  await step("answer lost three times: applied once", c.swallowed === 3 && (await t.note(q, "one")).likes === 1 && (await t.note(p, "one")).likes === 1, `${c.swallowed} answers lost`);

  c.halve = 2;
  await t.add(p, "browser", "cut halfway");
  await step("cut halfway through sending: arrives once", (await t.until(() => t.has(q, "cut halfway"), 30000)) && c.halved === 2 && (await times(q, "cut halfway")) === 1, `${c.halved} requests cut`);

  for (let i = 0; i < 30; i++) {
    if (i % 3 === 0) c.cut();
    await t.click(p, "liked", "like");
    await t.sleep(150);
    if (i % 3 === 1) c.join();
  }
  c.join();
  await t.until(async () => (await t.note(q, "liked")).likes >= 32, 60000);
  await t.sleep(2000);
  const likes = [(await t.note(p, "liked")).likes - 2, (await t.note(q, "liked")).likes - 2];
  await step("30 likes while the connection drops 10 times: each counted once", likes.join() === "30,30", `own browser ${likes[0]}, other ${likes[1]}`);

  c.hush();
  await t.add(p, "browser", "into the silence");
  await t.sleep(15000);
  const shown = await t.has(p, "into the silence");
  c.speak(); at = performance.now();
  await step("no answers for 15 s: shown, then arrives once", shown && (await t.until(() => t.has(q, "into the silence"), 60000)) && (await times(q, "into the silence")) === 1, `in ${since(at)} ms`);

  // Only PostgreSQL can tell that the bad note's folder doesn't exist.
  c.cut();
  await t.add(p, "browser", "good before");
  await t.until(() => t.has(p, "good before"));
  await p.click("#browser-bad");
  await t.until(() => t.has(p, "browser bad"));
  await t.add(p, "browser", "good after");
  await t.until(() => t.has(p, "good after"));
  const bad = await t.has(p, "browser bad");
  c.join();
  await t.until(async () => (await t.has(q, "good before")) && (await t.has(q, "good after")) && !(await t.has(p, "browser bad")), 40000);
  const [a1, a2, a3] = await Promise.all(["good before", "good after", "browser bad"].map((x) => t.has(p, x)));
  const [z1, z2, z3] = await Promise.all(["good before", "good after", "browser bad"].map((x) => t.has(q, x)));
  await step("a bad write among good ones made offline: only it is undone", bad && a1 && a2 && !a3 && z1 && z2 && !z3, `before/after/bad: own browser ${[a1, a2, a3]}, other ${[z1, z2, z3]}, bad one shown while cut: ${bad}`);

  c.cut();
  await t.add(p, "browser", "then closed");
  await t.until(() => t.has(p, "then closed"));
  await t.sleep(1000);
  await p.close();
  c.join();
  p = await t.open(b, base);
  await step("tab closed while cut: arrives once after opening it again", (await t.until(() => t.has(q, "then closed"), 60000)) && (await times(q, "then closed")) === 1);

  await t.sleep(3000);
  c.cut();
  await t.add(p, "browser", "server was killed");
  await t.until(() => t.has(p, "server was killed"));
  t.stopServer(s);
  const earlier = s.log;
  Object.assign(s, await t.startServer(4100, env), { earlier });
  c.join(); at = performance.now();
  await step("server killed and restarted while cut: arrives once", (await t.until(() => t.has(q, "server was killed"), 90000)) && (await times(q, "server was killed")) === 1, `in ${since(at)} ms`);

  // Commands need a connection, as Hologram documents, so this only records what happens.
  const before = p.logs.length;
  c.cut();
  await t.add(p, "server", "by command");
  await t.sleep(3000);
  c.join();
  await t.sleep(12000);
  measured.command = (await t.has(q, "by command")) ? "arrived" : "lost";
  console.log(`NOTE  a command sent while cut: ${measured.command}`);
  console.log(p.logs.slice(before).filter((l) => /command|fetch/i.test(l)).slice(0, 2).join("\n"));
  await t.add(p, "browser", "after the command");
  await step("the page goes on after a command failed", await t.until(() => t.has(q, "after the command"), 30000));

  t.check("what was deleted stays deleted", back.length === 0, back.join("; "));
  await t.sleep(3000);
  const stored = sql(`SELECT title || ':' || likes FROM hologram_data.note n JOIN hologram_data."user" o ON o.id = n.owner_id WHERE o.name = '${u}'`).split(/\r?\n/).sort().join();
  const shows = async (x) => (await own(x)).map((n) => `${n.title}:${n.likes}`).sort().join();
  const [a, z] = [await shows(p), await shows(q)], same = a === stored && z === stored;
  await step("both browsers show what Postgres has", same, same ? `${stored.split(",").length} notes` : `\n${a}\n${z}\n${stored}`);
}

// A minute against 300 monsters, saved in the browser, and what happens to its connection at which second.
const CUTS = [[4, "cut"], [9, "join"], [13, "swallow"], [18, "hush"], [28, "speak"], [33, "cut"], [34, "join"], [35, "cut"], [36, "join"], [37, "cut"], [38, "join"], [42, "halve"], [47, "cut"], [70, "join"]];

async function fight(c, browsers, base, cuts, name) {
  const b = await t.launch(dir());
  browsers.push(b);
  const p = await b.newPage(), errors = [];
  p.on("pageerror", (e) => errors.push(e.message));
  await p.setViewport({ width: 1280, height: 720 });
  await p.goto(base + "/game");
  await p.evaluate(() => localStorage.setItem("game", JSON.stringify({ auto: true, invincible: true, seconds: 60, local: true, monsters: 300 })));
  await p.waitForSelector("#enter");
  await t.sleep(1500);
  await p.click("#enter");
  await p.waitForSelector("#start", { timeout: 20000 });
  await t.sleep(1500);
  c.swallowed = c.halved = c.cuts = 0;
  await p.click("#start");
  await p.waitForFunction(() => window.__game?.step > 0, { timeout: 20000 });
  const began = performance.now(), samples = [], run = uuid(await p.evaluate(() => window.__game.runId)), todo = [...cuts];
  const look = () => p.evaluate(() => { const g = window.__game; return { kills: g.kills, gems: g.gemsPicked, shots: g.shots, over: g.over, drained: g.drained, waiting: g.queue.length - g.head }; });
  const over = cuts.length ? cuts[cuts.length - 1][0] : 0;
  let state = null, joined = null, saved = null;
  while (performance.now() - began < 420000) {
    const now = (performance.now() - began) / 1000;
    while (todo.length && todo[0][0] <= now) {
      const what = todo.shift()[1];
      if (what === "swallow") c.swallow = 4; else if (what === "halve") c.halve = 3; else c[what]();
      if (what === "join") joined = performance.now();
    }
    state = await look();
    const [kills, , shots] = sql(`SELECT kills, gems, shots FROM hologram_data.run WHERE id = '${run}'`).split("|").map(Number);
    samples.push([+now.toFixed(1), state.kills, kills, state.waiting]);
    if (state.drained && now > over && kills === state.kills && shots === state.shots) { saved = performance.now(); break; }
    await t.sleep(400);
  }
  await t.sleep(2000);
  const [rows, kills, gems, shots, left] = sql(`SELECT (SELECT count(*) FROM hologram_data.kill WHERE run_id = r.id), kills, gems, shots, (SELECT count(*) FROM hologram_data.gem WHERE run_id = r.id) FROM hologram_data.run r WHERE id = '${run}'`).split("|").map(Number);
  const own = await p.evaluate(() => { const g = window.__game, sorted = (a) => [...a].sort((x, y) => x - y), f = sorted(g.frames), m = sorted(g.requests.map((r) => r.ms)); return { left: g.gems.length, frameP50: f[f.length >> 1], frameP99: f[Math.floor(f.length * 0.99)], frameMax: f[f.length - 1], saveP50: m[m.length >> 1], playedMs: g.playedMs, drainedMs: g.drainedMs }; });
  const { left: ownLeft, ...times } = own;
  measured[name] = { samples, ...times, kills: state.kills, savedMs: saved && Math.round(saved - began), afterJoinMs: saved && joined ? Math.round(saved - joined) : null, cuts: c.cuts, swallowed: c.swallowed, halved: c.halved, errors };
  t.check(`${name}: plays on to its end`, state.over && state.drained && !errors.length, errors.slice(0, 3).join("\n"));
  t.check(`${name}: every kill, gem and shot is in Postgres once`, rows === state.kills && kills === state.kills && gems === state.gems && shots === state.shots && left === ownLeft, `browser ${state.kills}/${state.gems}/${state.shots}/${ownLeft} left, Postgres ${kills}/${gems}/${shots}/${left} left, ${rows} kill rows`);
  console.log("      " + JSON.stringify({ ...measured[name], samples: undefined }));
}

(async () => {
  const browsers = [], s = await t.startServer(4100, env), c = await cable(4200, 4100), base = "http://localhost:4200";
  const part = async (f) => {
    try { await f(); } catch (e) { t.check("no exception", false, e.stack); }
    c.join(); c.silent = false; c.swallow = c.halve = 0;
    while (browsers.length) await browsers.pop().close().catch(() => {});
  };
  if (ONLY !== "notes") await part(() => fight(c, browsers, base, [], "connected fight"));
  if (ONLY !== "notes") await part(() => fight(c, browsers, base, CUTS, "cut fight"));
  if (ONLY !== "fight") await part(() => notes(s, c, browsers, base));
  const errors = [...(s.earlier || []), ...s.log].join("").split("\n").filter((l) => /\[error\]/.test(l));
  measured.serverErrors = errors.length;
  console.log(`server errors: ${errors.length}\n` + [...new Set(errors)].slice(0, 8).join("\n"));
  c.close(); t.stopServer(s);
  fs.writeFileSync(path.join(os.tmpdir(), `offline_test_${MODE}.log`), [...(s.earlier || []), ...s.log].join(""));
  if (OUT) fs.writeFileSync(OUT, JSON.stringify({ mode: MODE, ...measured, checks: t.results }));
  t.finish(); process.exit();
})();
