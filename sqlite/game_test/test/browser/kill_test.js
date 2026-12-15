// What a crash of the node costs. A server write is answered from SQLite, so one the node dies with before
// PostgreSQL has it is lost, which is accepted. This checks that no more than that is: what was saved
// before is there, what is written after arrives once, and no browser is stuck.
const t = require("./lib");
const { execSync } = require("child_process");
const fs = require("fs"), os = require("os"), path = require("path");
const rows = () => /ROWS=(.*);/.exec(execSync(`mix run ${path.join(__dirname, "count.exs").replace(/\\/g, "/")}`, { cwd: path.resolve(__dirname, "../.."), env: { ...process.env, HOLOGRAM_START: "1", HOLOGRAM_DB_PASSTHROUGH: "true", PORT: "4109" } }).toString())[1].split(",");
(async () => {
  const u = Date.now().toString(36);
  const env = { HOLOGRAM_DB_PASSTHROUGH: "false", HOLOGRAM_DB_FLUSH_MS: "6000", HOLOGRAM_DB_TELEMETRY: "off" };
  const b = await t.launch(fs.mkdtempSync(path.join(os.tmpdir(), "holo-")));
  let s = await t.startServer(4100, env);
  let p = await t.open(b, s.base);
  await t.login(p, "kill" + u);
  const write = async (title) => {
    const answered = p.waitForResponse((r) => r.url().includes("/hologram/write") && r.status() === 200, { timeout: 60000 });
    await t.add(p, "browser", title);
    return (await (await answered).text()).includes("confirmed");
  };
  const count = (all, title) => all.filter((r) => r === title).length;
  for (let i = 1; i <= 3; i++) {
    const [saved, lost, after] = ["saved", "lost", "after"].map((w) => `killed ${u} ${i} ${w}`);
    await write(saved);
    await t.sleep(8000);
    await t.add(p, "server", lost);
    const confirmed = await t.until(async () => (await t.text(p, "#server-titles")).includes(lost), 4000);
    t.stopServer(s);
    const before = rows();
    s = await t.startServer(4100, env);
    await t.sleep(20000);
    const goesOn = await write(after);
    await t.sleep(8000);
    const now = rows();
    t.check(`round ${i}: only the write on the bus is lost`, confirmed && count(before, saved) === 1 && count(before, lost) === 0 && count(now, saved) === 1 && count(now, lost) === 0);
    t.check(`round ${i}: writes after the restart arrive once`, goesOn && count(now, after) === 1);
    console.log(`      browser still shows the lost row: ${await t.has(p, lost)}`);
    await p.reload(); await t.sleep(3000);
    console.log(`      after a reload: ${await t.has(p, lost)}`);
  }
  const b2 = await t.launch(fs.mkdtempSync(path.join(os.tmpdir(), "holo-")));
  const fresh = await t.open(b2, s.base);
  await t.login(fresh, "kill" + u);
  const titles = (await t.notes(fresh)).map((n) => n.title).filter((x) => x.startsWith(`killed ${u}`));
  t.check("another browser shows what PostgreSQL has", titles.length === 6 && !titles.some((x) => x.endsWith("lost")), titles.join(", "));
  await b.close(); await b2.close(); t.stopServer(s); t.finish(); process.exit();
})().catch((e) => { console.log(e.stack); process.exit(1); });
