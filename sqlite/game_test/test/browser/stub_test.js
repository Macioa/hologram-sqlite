const t = require("./lib");
const fs = require("fs"), os = require("os"), path = require("path");
// Hologram picks its database when it compiles.
const compile = (mode) => require("child_process").execSync("mix deps.compile hologram --force", { cwd: path.resolve(__dirname, "../.."), env: { ...process.env, HOLOGRAM_DB_PASSTHROUGH: mode }, stdio: "ignore" });
(async () => {
  const u = Date.now().toString(36);
  const prof = fs.mkdtempSync(path.join(os.tmpdir(), "holo-"));
  let s = await t.startServer(4100, { HOLOGRAM_DB_PASSTHROUGH: "true" });
  const b = await t.launch(prof);
  let p = await t.open(b, s.base);
  let b2, p2;
  try {
    await t.login(p, "alice" + u);
    t.check("ON login", true);
    await t.add(p, "browser", "b1" + u);
    t.check("ON browser write shows", await t.until(() => t.has(p, "b1" + u)));
    await t.add(p, "server", "s1" + u);
    t.check("ON server write syncs to browser", await t.until(() => t.has(p, "s1" + u)));
    t.check("ON server reads own write", await t.until(async () => (await t.text(p, "#server-titles")).includes("s1" + u)));
    b2 = await t.launch(fs.mkdtempSync(path.join(os.tmpdir(), "holo-")));
    p2 = await t.open(b2, s.base);
    await t.login(p2, "alice" + u);
    t.check("ON second browser has both", await t.until(async () => (await t.has(p2, "b1" + u)) && (await t.has(p2, "s1" + u))));
    await p.setOfflineMode(true);
    await t.add(p, "browser", "off" + u);
    t.check("ON offline write shows locally", await t.until(() => t.has(p, "off" + u)));
    await t.sleep(1000);
    t.check("ON offline write not elsewhere", !(await t.has(p2, "off" + u)));
    await p.setOfflineMode(false);
    t.check("ON offline write syncs after reconnect", await t.until(() => t.has(p2, "off" + u), 30000));

    // The same browser and database, the toggle off: queued writes must survive the stub.
    await b2.close();
    t.stopServer(s);
    await t.add(p, "browser", "queued" + u);
    compile("stub");
    s = await t.startServer(4100, { HOLOGRAM_DB_PASSTHROUGH: "stub" });
    t.check("OFF page renders with stub", s.log.join("").includes("Hologram.DB stub") || (await fetch(s.base + "/notes")).status === 200);
    const hit = await t.until(() => s.log.join("").includes("the stub database adapter stores no writes"), 40000);
    t.check("OFF browser batch reaches stub", hit);
    t.check("OFF browser keeps its write", await t.has(p, "queued" + u));
    await t.add(p, "server", "stubbed" + u);
    t.check("OFF server verbs hit stub", await t.until(() => s.log.join("").includes("stub: create"), 15000));
    t.stopServer(s);
    compile("true");
    s = await t.startServer(4100, { HOLOGRAM_DB_PASSTHROUGH: "true" });
    b2 = await t.launch(fs.mkdtempSync(path.join(os.tmpdir(), "holo-")));
    p2 = await t.open(b2, s.base);
    await t.login(p2, "alice" + u);
    t.check("ON again: queued write arrives", await t.until(() => t.has(p2, "queued" + u), 40000));
    t.check("ON again: stubbed write stored nowhere", !(await t.has(p2, "stubbed" + u)));
  } catch (e) { t.check("no exception", false, e.stack); console.log(p.logs.slice(-15).join("\n")); console.log(s.log.join("").slice(-3000)); }
  await b.close(); if (b2) await b2.close().catch(() => {});
  t.stopServer(s); t.finish(); process.exit();
})();
