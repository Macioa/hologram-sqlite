const puppeteer = require("puppeteer-core");
const CHROME = process.env.CHROME || "C:/Program Files/Google/Chrome/Application/chrome.exe";
const { spawn, execSync } = require("child_process");
const APP = require("path").resolve(__dirname, "../..");
const results = [];

async function startServer(port, env = {}) {
  const log = [];
  const child = spawn("elixir", ["--sname", `n${port}`, "--cookie", "holotest", "-S", "mix", "holo"], {
    cwd: APP, shell: true,
    env: { ...process.env, PORT: String(port), ...env },
  });
  child.stdout.on("data", (d) => log.push(d.toString()));
  child.stderr.on("data", (d) => log.push(d.toString()));
  const base = `http://localhost:${port}`;
  for (let i = 0; i < 600; i++) {
    try { const r = await fetch(base + "/notes"); if (r.status < 600) { if (r.status !== 200) log.push("STATUS " + r.status + (await r.text()).slice(0, 1500)); return { child, log, base, port }; } } catch {}
    await sleep(500);
  }
  console.log(log.join("").slice(-3000));
  stopServer({ child });
  throw new Error("server did not start");
}

// Kills only the process tree this script started.
function stopServer(s) { try { execSync(`taskkill /PID ${s.child.pid} /T /F`, { stdio: "ignore" }); } catch {} }

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const launch = (profile) => puppeteer.launch({ executablePath: CHROME, headless: true, userDataDir: profile, args: ["--no-first-run"] });

async function open(browser, base) {
  const page = await browser.newPage();
  page.logs = [];
  page.on("console", (m) => page.logs.push(m.text()));
  page.on("pageerror", (e) => page.logs.push("PAGEERROR " + e.message));
  await page.goto(base + "/notes");
  await sleep(1500);
  return page;
}

async function login(page, name) {
  await page.type("#login input", name);
  await page.click("#login button");
  await page.waitForSelector("#user", { timeout: 15000 });
  await sleep(1000);
}

async function add(page, where, title) {
  await page.$eval(`#${where}-add input`, (e) => (e.value = ""));
  await page.type(`#${where}-add input`, title);
  await page.click(`#${where}-add button`);
}

const notes = (page) => page.$$eval("#notes li", (ls) => ls.map((l) => ({
  title: l.querySelector(".title").textContent, body: l.querySelector(".body").textContent, likes: +l.querySelector(".likes").textContent })));
const has = (page, title) => notes(page).then((ns) => ns.some((n) => n.title === title));
const note = (page, title) => notes(page).then((ns) => ns.find((n) => n.title === title));
const click = (page, title, cls) => page.$eval(`li[data-title="${title}"] .${cls}`, (b) => b.click());
const text = (page, sel) => page.$eval(sel, (e) => e.textContent);

async function until(fn, ms = 15000) {
  const end = Date.now() + ms;
  while (Date.now() < end) { try { if (await fn()) return true; } catch {} await sleep(50); }
  return false;
}

function check(name, ok, extra = "") { results.push([name, !!ok]); console.log(`${ok ? "PASS" : "FAIL"}  ${name} ${extra}`); }
function finish() { const bad = results.filter((r) => !r[1]).length; console.log(`\n${results.length - bad}/${results.length} passed`); process.exitCode = bad ? 1 : 0; }

module.exports = { startServer, stopServer, sleep, launch, open, login, add, notes, has, note, click, text, until, check, finish, results };
