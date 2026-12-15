// Turns the results of game_profile.js into a page of charts: node game_report.js <dir>
const fs = require("fs");
const path = require("path");
const DIR = path.resolve(process.argv[2] || ".");
const runs = JSON.parse(fs.readFileSync(path.join(DIR, "results.json")));
const has = (f) => fs.existsSync(path.join(DIR, f));

const NAMES = { native: "Native", together: "Native, one transaction per request", sqlite: "SQLite adapter" };
const SLOT = { sqlite: 1, native: 2, together: 3 };
const modes = Object.keys(NAMES).filter((m) => runs.some((r) => r.name === m));
const of = (m) => runs.filter((r) => r.name === m);
const pick = (a, q) => { const s = [...a].sort((x, y) => x - y); return s.length ? s[Math.min(s.length - 1, Math.floor(s.length * q))] : 0; };
const med = (a) => pick(a, 0.5), sum = (a) => a.reduce((x, y) => x + y, 0), mean = (a) => (a.length ? sum(a) / a.length : 0);
const n = (v, d = v < 10 ? 1 : 0) => v.toLocaleString("en-US", { minimumFractionDigits: d, maximumFractionDigits: d });
const ms = (v) => `${n(v)} ms`, sec = (v) => `${n(v / 1000, 1)} s`;
const esc = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/"/g, "&quot;");
// The run whose total time is in the middle stands for its mode where one run has to be drawn.
const typical = (m) => [...of(m)].sort((a, b) => a.landedMs - b.landedMs)[Math.floor((of(m).length - 1) / 2)];
const spread = (m, f, show) => { const v = of(m).map(f); const lo = show(Math.min(...v)), hi = show(Math.max(...v)); return lo === hi ? lo : `${lo} to ${hi}`; };

const OPS = [["create", "Create"], ["delete", "Delete"], ["update", "Update"], ["read", "Read one row"], ["list", "Best five runs"]];
const calls = (r, op) => r.requests.flatMap((q) => q.calls.filter((c) => c[0] === op).map((c) => c[1] / 1000));
const httpMs = (r) => mean(r.http.map((h) => h[1]));
const PARTS = [["Writes", (r) => sum(["create", "delete", "update"].flatMap((o) => calls(r, o))) / r.requests.length], ["Reads", (r) => sum(["read", "list"].flatMap((o) => calls(r, o))) / r.requests.length],
  ["Rest of the request", (r) => Math.max(0, httpMs(r) - sum(OPS.flatMap(([o]) => calls(r, o))) / r.requests.length)], ["Browser", (r) => Math.max(0, mean(r.requests.map((q) => q.ms)) - httpMs(r))]];

function ticks(max, count = 5) {
  const raw = max / count, mag = 10 ** Math.floor(Math.log10(raw)), step = [1, 2, 2.5, 5, 10].map((k) => k * mag).find((k) => k >= raw);
  return Array.from({ length: Math.ceil(max / step) + 1 }, (_, i) => i * step);
}
const legend = (items) => `<div class="legend">${items.map(([slot, name]) => `<span><i style="background:var(--s${slot})"></i>${esc(name)}</span>`).join("")}</div>`;
const figure = (title, note, body) => `<section><h2>${title}</h2><p class="note">${note}</p>${body}</section>`;

function lines(series, { unit, xNote, mark }) {
  const W = 920, H = 320, L = 62, R = 24, T = 14, B = 40;
  const xs = ticks(Math.max(...series.flatMap((s) => s.points.map((p) => p[0]))), 8), ys = ticks(Math.max(...series.flatMap((s) => s.points.map((p) => p[1]))));
  const x = (v) => L + (v / xs.at(-1)) * (W - L - R), y = (v) => H - B - (v / ys.at(-1)) * (H - T - B);
  return legend(series.map((s) => [s.slot, s.name])) + `<svg class="lines" viewBox="0 0 ${W} ${H}" role="img" data-x0="${L}" data-x1="${W - R}" data-max="${xs.at(-1)}" data-unit="${unit}" data-series="${esc(JSON.stringify(series.map((s) => [s.name, s.slot, s.points])))}">`
    + ys.map((v) => `<line class="grid" x1="${L}" x2="${W - R}" y1="${y(v)}" y2="${y(v)}"/><text x="${L - 8}" y="${y(v) + 4}" text-anchor="end">${n(v, 0)}</text>`).join("")
    + xs.map((v) => `<text x="${x(v)}" y="${H - B + 18}" text-anchor="middle">${n(v, 0)}</text>`).join("") + `<text x="${(L + W - R) / 2}" y="${H - 4}" text-anchor="middle">${xNote}</text>`
    + (mark ? `<line class="mark" x1="${x(mark[0])}" x2="${x(mark[0])}" y1="${T}" y2="${H - B}"/><text x="${x(mark[0]) + 6}" y="${T + 10}">${mark[1]}</text>` : "")
    + series.map((s) => `<polyline points="${s.points.map((p) => `${x(p[0]).toFixed(1)},${y(p[1]).toFixed(1)}`).join(" ")}" style="stroke:var(--s${s.slot})"/>`).join("")
    + `<line class="hair" y1="${T}" y2="${H - B}" visibility="hidden"/></svg>`;
}

// Bars in groups, every bar with its value at the tip.
function bars(groups, show, legendOf) {
  const W = 920, L = 250, R = 90, BAR = 16, GAP = 2, PAD = 16;
  const max = Math.max(...groups.flatMap((g) => g.bars.map((b) => b.value)));
  let y = 4, out = "";
  for (const g of groups) {
    const tall = g.bars.length * (BAR + GAP);
    out += `<text class="name" x="${L - 12}" y="${y + tall / 2 + 4}" text-anchor="end">${esc(g.name)}</text>`;
    for (const b of g.bars) {
      const w = Math.max(2, (b.value / max) * (W - L - R)), r = Math.min(4, w / 2);
      out += `<g data-tip="${esc(`${b.name}: ${b.tip || show(b.value)}`)}"><rect x="0" y="${y}" width="${W}" height="${BAR}" fill="transparent"/><path d="M${L},${y}h${w - r}a${r},${r} 0 0 1 ${r},${r}v${BAR - 2 * r}a${r},${r} 0 0 1 ${-r},${r}h${-(w - r)}z" style="fill:var(--s${b.slot})"/><text x="${L + w + 6}" y="${y + 12}">${show(b.value)}</text></g>`;
      y += BAR + GAP;
    }
    y += PAD;
  }
  return (legendOf ? legend(legendOf) : "") + `<svg viewBox="0 0 ${W} ${y - PAD + 6}" role="img"><line class="base" x1="${L}" x2="${L}" y1="0" y2="${y - PAD + 4}"/>${out}</svg>`;
}

function stacks(rows, parts) {
  const W = 920, L = 250, R = 90, BAR = 24, max = Math.max(...rows.map((r) => sum(r.values)));
  let y = 6, out = "";
  for (const r of rows) {
    out += `<text class="name" x="${L - 12}" y="${y + 16}" text-anchor="end">${esc(r.name)}</text>`;
    let x = L;
    r.values.forEach((v, i) => {
      const w = (v / max) * (W - L - R);
      if (w > 2) out += `<g data-tip="${esc(`${parts[i]}: ${ms(v)}`)}"><rect x="${x}" y="${y}" width="${w - 2}" height="${BAR}" style="fill:var(--p${i + 1})"/></g>`;
      x += w;
    });
    out += `<text x="${x + 6}" y="${y + 16}">${ms(sum(r.values))}</text>`;
    y += BAR + 16;
  }
  return `<div class="legend">${parts.map((p, i) => `<span><i style="background:var(--p${i + 1})"></i>${p}</span>`).join("")}</div><svg viewBox="0 0 ${W} ${y}" role="img">${out}</svg>`;
}

const table = (head, rows) => `<div class="scroll"><table><thead><tr>${head.map((h) => `<th>${h}</th>`).join("")}</tr></thead><tbody>${rows.map((r) => `<tr>${r.map((c, i) => (i ? `<td>${c}</td>` : `<th>${c}</th>`)).join("")}</tr>`).join("")}</tbody></table></div>`;
const each = (f) => modes.map(f);

const fight = runs[0], writesOf = (r) => sum(r.requests.map((q) => q.writes));
const backlog = each((m) => ({ name: NAMES[m], slot: SLOT[m], points: typical(m).timeline.map(([t, waiting]) => [t / 1000, waiting]) }));
const answers = each((m) => ({ name: NAMES[m], slot: SLOT[m], points: typical(m).requests.map((q) => [q.at / 1000, q.ms]) }));
const answerOf = (m, q) => med(of(m).map((r) => pick(r.requests.map((x) => x.ms), q)));
const landed = (m) => med(of(m).map((r) => r.landedMs));
const rate = (r) => writesOf(r) / (r.drainedMs / 1000);
const same = runs.every((r) => Object.entries(fight.summary).every(([k, v]) => r.summary?.[k] === v));
const refused = sum(runs.map((r) => sum(r.requests.map((q) => q.calls.filter((c) => c[2]).length))));

const video = (f, name) => (has(f) ? `<figure><video src="${f}" controls muted loop playsinline preload="metadata"></video><figcaption>${name}</figcaption></figure>` : "");

const html = `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Swarm: native Hologram.DB and the SQLite adapter</title><style>
:root{color-scheme:light;--bg:#f7f7f5;--card:#fff;--ink:#191919;--soft:#666;--line:#e4e4e0;--s1:#257de0;--s2:#f47230;--s3:#00b894;--p1:#ee7fac;--p2:#008a17;--p3:#6a4ce2;--p4:#ec4647}
@media (prefers-color-scheme:dark){:root{color-scheme:dark;--bg:#111;--card:#191919;--ink:#efefef;--soft:#9c9c9c;--line:#333;--s1:#338ced;--s2:#e76624;--s3:#00a888;--p1:#e24d8b;--p2:#0aac23;--p3:#9887ef;--p4:#eb6263}}
body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.5 system-ui,sans-serif}main{max-width:980px;margin:0 auto;padding:40px 20px 80px}
h1{font-size:30px;line-height:1.2;margin:0 0 8px}h2{font-size:19px;margin:0}.note,.lead{color:var(--soft);margin:4px 0 14px;max-width:72ch}
section{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:20px 22px;margin:18px 0}
.tiles{display:grid;grid-template-columns:repeat(auto-fit,minmax(230px,1fr));gap:14px;margin:22px 0}.tile{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:14px 18px}.tile b{display:block;font-size:26px;font-weight:600}.tile small{color:var(--soft);display:block}
svg{width:100%;height:auto;display:block}svg text{fill:var(--soft);font-size:12px}svg .name{fill:var(--ink);font-size:13px}.grid{stroke:var(--line)}.base{stroke:var(--soft)}.mark{stroke:var(--soft);stroke-width:1.5;stroke-dasharray:6 4}.hair{stroke:var(--soft)}polyline{fill:none;stroke-width:2;stroke-linejoin:round;stroke-linecap:round}
.legend{display:flex;flex-wrap:wrap;gap:6px 18px;font-size:13px;margin:0 0 10px}.legend i{display:inline-block;width:12px;height:12px;border-radius:3px;margin-right:6px;vertical-align:-1px}
.scroll{overflow-x:auto}table{border-collapse:collapse;width:100%;font-size:14px;font-variant-numeric:tabular-nums}th,td{text-align:left;padding:8px 10px;border-bottom:1px solid var(--line);vertical-align:top}thead th{color:var(--soft);font-weight:500}tbody th{font-weight:500}
.videos{display:grid;grid-template-columns:repeat(auto-fit,minmax(360px,1fr));gap:14px}figure{margin:0}video{width:100%;border-radius:8px;background:#000}figcaption{font-size:14px;color:var(--soft)}
#tip{position:fixed;pointer-events:none;background:var(--ink);color:var(--bg);font-size:13px;padding:6px 10px;border-radius:6px;display:none;white-space:pre;z-index:9}li{margin:6px 0}
</style></head><body><main>
<h1>Swarm: the same fight on native Hologram.DB and on the SQLite adapter</h1>
<p class="lead">A wizard against 3,000 monsters for ${fight.seconds} seconds. Autopilot and a fixed seed make every run the same fight: ${n(fight.kills, 0)} kills and ${n(fight.shots, 0)} shots. Every kill and gem is saved as a row, up to 120 at a time, and the next request waits for the answer to the last.</p>
<div class="tiles">${each((m) => `<div class="tile"><small>${NAMES[m]}</small><b>${sec(landed(m))}</b><small>from the start until the whole fight was in Postgres</small><b>${ms(answerOf(m, 0.5))}</b><small>a typical answer from the server</small></div>`).join("")}</div>
${has("native.mp4") ? `<section><h2>Videos</h2><p class="note">Grey ghosts are kills the server hasn't saved yet. Recording slows the browser, so the numbers on this page come from runs that weren't recorded.</p><div class="videos">${video("native.mp4", "Native Hologram.DB")}${video("sqlite.mp4", "SQLite adapter")}</div></section>` : ""}
${figure("Writes waiting to be saved", `The queue in the browser during one typical run of each. The fight makes about ${n(writesOf(fight) / fight.seconds, 0)} writes a second.`, lines(backlog, { unit: "writes", xNote: "Seconds since the start", mark: [fight.seconds, "Fight over"] }))}
${figure("How long each answer took", "Every request of the same runs, from sending it until the browser had handled the answer.", lines(answers, { unit: "ms", xNote: "Seconds since the start, when the request was sent", mark: [fight.seconds, "Fight over"] }))}
${figure("Where the time of a request goes", "Average over all requests and runs.", stacks(each((m) => ({ name: NAMES[m].replace(", one transaction per request", ", one transaction"), values: PARTS.map(([, f]) => mean(of(m).map(f))) })), PARTS.map((p) => p[0])))}
${figure("Time of one database call", "The middle value of every call, timed in the server's command.", bars(OPS.map(([op, name]) => ({ name, bars: each((m) => { const c = of(m).flatMap((r) => calls(r, op)); return { name: NAMES[m], slot: SLOT[m], value: med(c), tip: `${ms(med(c))}, 95th percentile ${ms(pick(c, 0.95))}, ${n(c.length, 0)} calls` }; }) })), ms, each((m) => [SLOT[m], NAMES[m]])))}
${figure("Commits in Postgres for one fight", "Middle of the runs, from Postgres's own counter. It includes Hologram's background work, like its sync polling, so a longer run counts more of that.", bars(each((m) => ({ name: NAMES[m].replace(", one transaction per request", ", one transaction"), bars: [{ name: NAMES[m], slot: SLOT[m], value: med(of(m).map((r) => r.postgres.commits)) }] })), (v) => n(v, 0)))}
<section><h2>All numbers</h2><p class="note">Lowest to highest over ${of(modes[0]).length} runs each.</p>${table(["", ...each((m) => NAMES[m])], [
  ["Answer, median", ...each((m) => spread(m, (r) => med(r.requests.map((q) => q.ms)), ms))],
  ["Answer, 95th percentile", ...each((m) => spread(m, (r) => pick(r.requests.map((q) => q.ms), 0.95), ms))],
  ["Slowest answer", ...each((m) => spread(m, (r) => Math.max(...r.requests.map((q) => q.ms)), ms))],
  ["Whole fight in Postgres after", ...each((m) => spread(m, (r) => r.landedMs, sec))],
  ["Writes answered a second", ...each((m) => spread(m, rate, (v) => n(v, 0)))],
  ["Most writes waiting", ...each((m) => spread(m, (r) => Math.max(...r.timeline.map((t) => t[1])), (v) => n(v, 0)))],
  ["Postgres commits", ...each((m) => spread(m, (r) => r.postgres.commits, (v) => n(v, 0)))],
  ["Rows Postgres wrote", ...each((m) => spread(m, (r) => r.postgres.written, (v) => n(v, 0)))],
  ["Rows Postgres fetched", ...each((m) => spread(m, (r) => r.postgres.fetched, (v) => n(v, 0)))],
  ["Postgres log written", ...each((m) => spread(m, (r) => r.postgres.walBytes / 1e6, (v) => `${n(v, 1)} MB`))],
  ["Frame, median", ...each((m) => spread(m, (r) => med(r.frames), ms))],
  ["Frame, 99th percentile", ...each((m) => spread(m, (r) => pick(r.frames, 0.99), ms))],
])}</section>
<section><h2>How to read this</h2><ul>
<li><b>Same data in the end:</b> ${same ? `all ${runs.length} runs left the same ${n(fight.summary.kills, 0)} kills, ${n(fight.summary.gems, 0)} picked gems and ${n(fight.summary.shots, 0)} shots in Postgres` : "the runs did NOT leave the same data in Postgres"}, and ${n(refused, 0)} calls were refused.</li>
<li><b>The adapter answers before Postgres has the write.</b> A crash loses what is still on its way, and a refused write is undone afterwards. Native has saved it when it answers.</li>
<li><b>No counting in this fight.</b> The game takes its kill total from the run's own row. An earlier version counted the kill rows on every request, which took the adapter about 104 ms and native about 2 ms. The adapter still counts that slowly.</li>
<li><b>One request at a time is the game's choice,</b> so this shows what waiting for each answer costs, not the most Postgres can take. Native would probably save more a second with several requests in parallel, which wasn't measured.</li>
<li><b>Frames are the browser's work.</b> They're slower where more ghosts are waiting to be drawn.</li>
<li><b>One player, one laptop,</b> with browser, server and Postgres on the same machine.</li>
</ul></section></main><div id="tip"></div><script>
const tip=document.getElementById("tip"),show=(e,t)=>{tip.textContent=t;tip.style.display="block";tip.style.left=Math.min(e.clientX+14,innerWidth-tip.offsetWidth-8)+"px";tip.style.top=e.clientY+14+"px"},hide=()=>tip.style.display="none";
document.querySelectorAll("[data-tip]").forEach(g=>{g.onpointermove=e=>show(e,g.dataset.tip);g.onpointerleave=hide});
document.querySelectorAll("svg.lines").forEach(s=>{const d=s.dataset,series=JSON.parse(d.series),hair=s.querySelector(".hair");
s.onpointermove=e=>{const b=s.getBoundingClientRect(),px=(e.clientX-b.left)/b.width*920,x0=+d.x0,x1=+d.x1;if(px<x0||px>x1)return s.onpointerleave();const at=(px-x0)/(x1-x0)*d.max;hair.setAttribute("x1",px);hair.setAttribute("x2",px);hair.setAttribute("visibility","visible");
show(e,at.toFixed(1)+" s\\n"+series.map(([name,,p])=>{if(at>p[p.length-1][0]+1)return name+": done";const q=p.reduce((a,c)=>Math.abs(c[0]-at)<Math.abs(a[0]-at)?c:a);return name+": "+Math.round(q[1]).toLocaleString("en-US")+" "+d.unit}).join("\\n"))};s.onpointerleave=()=>{hair.setAttribute("visibility","hidden");hide()}});
</script></body></html>`;
fs.writeFileSync(path.join(DIR, "report.html"), html);
console.log(path.join(DIR, "report.html"));
