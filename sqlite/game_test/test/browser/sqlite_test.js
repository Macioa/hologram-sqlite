const t = require("./lib");
const fs = require("fs"), os = require("os"), path = require("path");
const dir = () => fs.mkdtempSync(path.join(os.tmpdir(), "holo-"));
(async () => {
  const u = Date.now().toString(36);
  const env = { HOLOGRAM_DB_PASSTHROUGH: process.argv[2] || "false", HOLOGRAM_DB_TELEMETRY: "off" };
  const browsers = [];
  const launch = async () => { const b = await t.launch(dir()); browsers.push(b); return b; };
  let s = await t.startServer(4100, env), s2, p, p2;
  try {
    const b = await launch();
    p = await t.open(b, s.base);
    await t.login(p, "alice" + u);
    const b2 = await launch();
    p2 = await t.open(b2, s.base);
    await t.login(p2, "alice" + u);

    await t.add(p, "browser", "b1");
    t.check("browser write shows in own and second browser", (await t.until(() => t.has(p, "b1"))) && (await t.until(() => t.has(p2, "b1"))));
    await t.add(p, "server", "s1");
    t.check("server write: own session reads it at once", await t.until(async () => (await t.text(p, "#server-titles")).includes("s1")));
    t.check("server write: other browser gets it", await t.until(() => t.has(p2, "s1")));

    await t.click(p2, "s1", "server-like");
    t.check("server update reaches the other browser", await t.until(async () => (await t.note(p, "s1")).likes === 1));
    await t.click(p, "s1", "server-delete");
    t.check("server delete: own read lacks it", await t.until(async () => { const x = await t.text(p, "#server-titles"); return x.includes("b1") && !x.includes("s1"); }));
    t.check("server delete reaches both browsers", (await t.until(async () => !(await t.has(p, "s1")))) && (await t.until(async () => !(await t.has(p2, "s1")))));
    await p.reload(); await t.sleep(2000);
    t.check("deleted row doesn't come back on reload", !(await t.has(p, "s1")) && (await t.has(p, "b1")));

    // A page rendered just before another browser's write has to catch up with it.
    const b3 = await launch();
    const p3 = await t.open(b3, s.base);
    await t.login(p3, "alice" + u);
    await p3.reload(); await t.sleep(300);
    await t.add(p2, "browser", "after cache");
    await t.sleep(300);
    await p3.reload();
    t.check("a reloaded page catches up", await t.until(() => t.has(p3, "after cache")));
    await t.sleep(6000);
    t.check("and stays caught up", await t.has(p3, "after cache"));
    await b3.close();

    // Offline edit, tab closed, reopened.
    await p.setOfflineMode(true);
    await t.add(p, "browser", "offline");
    await t.until(() => t.has(p, "offline"));
    await t.click(p, "b1", "edit");
    await t.sleep(1000);
    t.check("offline write isn't elsewhere", !(await t.has(p2, "offline")));
    await p.close();
    p = await t.open(b, s.base);
    t.check("offline write and edit arrive after close and reopen", await t.until(async () => (await t.has(p2, "offline")) && (await t.note(p2, "b1")).body === "edited in browser", 60000));
    t.check("offline write is there once", (await t.notes(p2)).filter((n) => n.title === "offline").length === 1);

    // The same batch again.
    let sent, answer;
    p.on("request", (r) => { if (r.url().includes("/hologram/write") && !sent) sent = { url: r.url(), body: r.postData(), headers: r.headers() }; });
    p.on("response", async (r) => { if (r.url().includes("/hologram/write") && !answer) answer = await r.text().catch(() => null); });
    await t.add(p, "browser", "twice");
    await t.until(() => answer);
    const again = await p.evaluate(async ({ url, body, headers }) => { const r = await fetch(url, { method: "POST", body, headers }); return r.text(); }, sent);
    t.check("same batch again: same answer", again === answer, again === answer ? "" : `\n${answer}\n${again}`);
    await t.sleep(1000);
    t.check("same batch again: applied once", (await t.notes(p2)).filter((n) => n.title === "twice").length === 1);

    // One bad write in a group.
    await p.click("#server-mixed");
    t.check("bad write in a group: save failed is pushed", await t.until(async () => (await t.text(p, "#save-failed")) === "create mixed bad"));
    t.check("bad write in a group: the others are kept", (await t.until(async () => (await t.has(p2, "mixed 1")) && (await t.has(p2, "mixed 2")))) && !(await t.has(p2, "mixed bad")));
    t.check("bad write in a group: gone from the session's own browser", await t.until(async () => (await t.has(p, "mixed 1")) && !(await t.has(p, "mixed bad"))));

    // Another user.
    const b4 = await launch();
    const bob = await t.open(b4, s.base);
    await t.login(bob, "bob" + u);
    t.check("another user sees none of the private rows", (await t.notes(bob)).length === 0);
    await t.click(p, "b1", "share");
    t.check("shared row reaches the other user", await t.until(() => t.has(bob, "b1")));
    await bob.setOfflineMode(true);
    await t.click(bob, "b1", "like");
    await t.click(p, "b1", "server-like");
    await t.sleep(500);
    await bob.setOfflineMode(false);
    t.check("two users' changes to one row are both kept", await t.until(async () => (await t.note(p2, "b1")).likes === 2 && (await t.note(bob, "b1")).likes === 2, 40000));

    // A second node on the same database.
    s2 = await t.startServer(4101, env);
    const b5 = await launch();
    const far = await t.open(b5, s2.base);
    await t.login(far, "alice" + u);
    t.check("second node shows what the first saved", await t.until(() => t.has(far, "b1")));
    await t.add(p, "server", "from node 1");
    t.check("server write travels node 1 -> 2", await t.until(() => t.has(far, "from node 1")));
    await t.add(far, "server", "from node 2");
    t.check("server write travels node 2 -> 1", await t.until(() => t.has(p, "from node 2")));
    await t.add(far, "browser", "browser on 2");
    t.check("browser write travels node 2 -> 1", await t.until(() => t.has(p, "browser on 2")));
    t.stopServer(s2); s2 = null;

    // Writes wait on the bus for 6 s from here, so a server write answered sooner is answered from SQLite.
    t.stopServer(s);
    s = await t.startServer(4100, { ...env, HOLOGRAM_DB_FLUSH_MS: "6000" });
    { const old = p, old2 = p2; p = await t.open(b, s.base); await old.close(); p2 = await t.open(b2, s.base); await old2.close(); }
    await t.sleep(3000);
    let at = Date.now();
    await t.add(p, "server", "from sqlite");
    t.check("server write is answered from SQLite", (await t.until(async () => (await t.text(p, "#server-titles")).includes("from sqlite"), 4000)) && !(await t.has(p2, "from sqlite")), `in ${Date.now() - at} ms, with a 6000 ms bus`);
    at = Date.now();
    await p.reload();
    t.check("a reload has PostgreSQL save it first, and shows it", await t.until(() => t.has(p, "from sqlite"), 5000), `in ${Date.now() - at} ms`);
    t.check("the other browser gets it too", await t.until(() => t.has(p2, "from sqlite")));

    // PostgreSQL judges a browser's batch before the browser is answered.
    await p.click("#browser-bad");
    t.check("bad browser write: taken back in the browser", await t.until(async () => !(await t.has(p, "browser bad"))));
    await p.reload(); await t.sleep(2000);
    t.check("bad browser write: a reload doesn't bring it back", !(await t.has(p, "browser bad")) && (await t.has(p, "from sqlite")));

    await t.add(p2, "browser", "change me");
    await t.add(p2, "browser", "delete me");
    await t.until(async () => (await t.has(p, "change me")) && (await t.has(p, "delete me")), 30000);
    await t.sleep(500);
    at = Date.now();
    await p2.click("#change-and-logout");
    const ok = await t.until(async () => (await t.has(p, "created last")) && (await t.has(p, "changed last")) && !(await t.has(p, "delete me")) && !(await t.has(p, "change me")));
    t.check("logout lands pending create, update and delete", ok, `in ${Date.now() - at} ms, with a 6000 ms bus`);
    t.check("logout leaves the browser without the private rows", await t.until(async () => (await p2.$("#login")) && !(await t.has(p2, "from sqlite"))));
    await t.sleep(8000);
    const left = (await t.notes(p2)).map((n) => n.title);
    t.check("and once everything is saved, only the shared one shows", left.join() === "b1", left.join());
  } catch (e) { t.check("no exception", false, e.stack); if (p) console.log(p.logs.slice(-10).join("\n")); }
  const errors = s.log.join("").split("\n").filter((l, i, a) => !/econnaborted|client #PID.*exited|^\[error\] GenServer #PID.*terminating/.test(l) && /\[error\]|\*\* \(/.test(l));
  t.check("no server errors", errors.length === 0, errors.slice(0, 15).join("\n"));
  for (const b of browsers) await b.close().catch(() => {});
  t.stopServer(s); if (s2) t.stopServer(s2);
  fs.writeFileSync(path.join(os.tmpdir(), "sqlite_test_server.log"), s.log.join(""));
  t.finish(); process.exit();
})();
