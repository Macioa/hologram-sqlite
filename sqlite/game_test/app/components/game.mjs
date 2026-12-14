// The game's loop, kept out of Hologram's state so it runs at the screen's rate. It steps at a fixed
// 60 Hz from a fixed seed, so every run with the autopilot on is the same fight whatever the database
// does. What happens goes into a queue that is saved through Hologram, one request at a time: a killed
// monster leaves a soul, which stays until its kill is saved.

const W = 1280, H = 720, STEP = 1000 / 60;
const MONSTERS = 3000, BULLETS = 6000, CELL = 26, COLS = 120, ROWS = 90;
const WRITES_PER_REQUEST = 120, REQUEST_GAP_MS = 100;
// Saved in the browser, every action is a batch, and Hologram sends those one at a time.
const LOCAL_GAP_MS = 1000;

const svg = (size, body) => `<svg xmlns="http://www.w3.org/2000/svg" width="${size * 2}" height="${size * 2}" viewBox="0 0 32 32">${body}</svg>`;
const eyes = (y, r = 2.6) => `<circle cx="11.5" cy="${y}" r="${r}" fill="#fff"/><circle cx="20.5" cy="${y}" r="${r}" fill="#fff"/><circle cx="12" cy="${y + 0.5}" r="1.2" fill="#111"/><circle cx="20" cy="${y + 0.5}" r="1.2" fill="#111"/>`;
const ART = {
  hero: [44, `<path d="M8 28 L16 10 L24 28Z" fill="#3b82f6"/><circle cx="16" cy="9" r="6" fill="#fcd9b6"/><path d="M9 8 L16 0 L23 8Z" fill="#1d4ed8"/><circle cx="16" cy="1.5" r="1.8" fill="#fde047"/><circle cx="14" cy="9.5" r="1" fill="#111"/><circle cx="18" cy="9.5" r="1" fill="#111"/><path d="M26 6 V28" stroke="#a16207" stroke-width="2"/><circle cx="26" cy="5" r="3" fill="#f0abfc"/>`],
  slime: [24, `<path d="M4 27 Q3 10 16 8 Q29 10 28 27Z" fill="#4ade80"/><path d="M4 27 H28" stroke="#15803d" stroke-width="2"/>${eyes(17)}`],
  bat: [24, `<path d="M16 12 L2 6 L5 18 L11 17 L16 24 L21 17 L27 18 L30 6Z" fill="#a78bfa"/><path d="M12 11 L13 6 L16 10 L19 6 L20 11Z" fill="#a78bfa"/>${eyes(15, 2)}`],
  imp: [26, `<path d="M8 8 L5 1 L13 6Z M24 8 L27 1 L19 6Z" fill="#fca5a5"/><circle cx="16" cy="17" r="11" fill="#ef4444"/><path d="M10 22 Q16 27 22 22" stroke="#450a0a" stroke-width="2" fill="none"/>${eyes(15)}`],
  brute: [36, `<rect x="4" y="6" width="24" height="23" rx="6" fill="#f59e0b"/><path d="M9 22 H23 M11 22 V26 M16 22 V26 M21 22 V26" stroke="#451a03" stroke-width="2"/><path d="M8 11 L14 13 M24 11 L18 13" stroke="#451a03" stroke-width="2"/>${eyes(16)}`],
  bolt: [11, `<circle cx="16" cy="16" r="15" fill="#fde047" opacity=".35"/><circle cx="16" cy="16" r="9" fill="#fef9c3"/>`],
  gem: [15, `<path d="M16 2 L28 13 L16 30 L4 13Z" fill="#22d3ee"/><path d="M16 2 L16 30 M4 13 H28" stroke="#cffafe" stroke-width="1.5"/>`],
  soul: [16, `<path d="M6 28 V14 A10 10 0 0 1 26 14 V28 L21 24 L16 28 L11 24Z" fill="#e2e8f0"/><circle cx="12.5" cy="14" r="2" fill="#334155"/><circle cx="19.5" cy="14" r="2" fill="#334155"/>`],
};
const KINDS = [
  { name: "slime", hp: 13, speed: 0.75 },
  { name: "bat", hp: 11, speed: 1.5 },
  { name: "imp", hp: 22, speed: 1.05 },
  { name: "brute", hp: 55, speed: 0.6 },
];

let art = null, game = null;

async function loadArt() {
  if (art) return art;
  const loaded = {};
  for (const [name, [size, body]] of Object.entries(ART)) {
    const image = new Image();
    image.src = "data:image/svg+xml," + encodeURIComponent(svg(size, body));
    await image.decode();
    loaded[name] = { size, half: size / 2, bitmap: await createImageBitmap(image, { resizeWidth: size, resizeHeight: size, resizeQuality: "high" }) };
  }
  return (art = loaded);
}

function random(seed) {
  return () => {
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// An id as Hologram makes them: a UUIDv7 in 22 base62 digits.
const DIGITS = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
function newId() {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  let ms = Date.now();
  for (let i = 5; i >= 0; i--) { bytes[i] = ms % 256; ms = Math.floor(ms / 256); }
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  let number = bytes.reduce((n, b) => (n << 8n) | BigInt(b), 0n), id = "";
  for (let i = 0; i < 22; i++) { id = DIGITS[Number(number % 62n)] + id; number /= 62n; }
  return id;
}

function options() {
  return { auto: true, seconds: 0, invincible: false, together: false, local: false, monsters: MONSTERS, ...JSON.parse(localStorage.getItem("game") || "{}") };
}

function steer(on) {
  localStorage.setItem("game", JSON.stringify({ ...options(), auto: !on }));
  if (game) game.opts.auto = !on;
}

function local() {
  return options().local;
}

function saveLocally(on) {
  localStorage.setItem("game", JSON.stringify({ ...options(), local: on }));
}

async function start(runId, mode) {
  if (game) game.stopped = true;
  const sprites = await loadArt();
  const canvas = document.getElementById("arena");
  const ctx = canvas.getContext("2d", { alpha: false });
  scrollTo(0, 0);
  const opts = options(), rnd = random(20261212), monsters = opts.monsters;
  const keys = new Set();
  const g = (game = window.__game = {
    runId, mode, opts, stopped: false, over: false, drained: false, startedAt: performance.now(),
    step: 0, kills: 0, shots: 0, gemsPicked: 0, hp: 100, px: 0, py: 0,
    queue: [], head: 0, inFlight: null, lastSent: 0, souls: new Map(), soulId: 0, gems: [], shotsUnsaved: 0,
    requests: [], timeline: [], frames: [], summary: null,
  });

  const mx = new Float32Array(monsters), my = new Float32Array(monsters), mhp = new Int8Array(monsters);
  const mk = new Uint8Array(monsters), hurt = new Uint8Array(monsters), next = new Int32Array(monsters);
  const bx = new Float32Array(BULLETS), by = new Float32Array(BULLETS), bvx = new Float32Array(BULLETS), bvy = new Float32Array(BULLETS);
  const life = new Uint8Array(BULLETS), pierce = new Uint8Array(BULLETS), last = new Int16Array(BULLETS), grid = new Int32Array(COLS * ROWS);
  let bullets = 0;

  const spawn = (i, near) => {
    const angle = rnd() * Math.PI * 2, far = near ? 260 + rnd() * 700 : 760 + rnd() * 260, roll = rnd();
    mx[i] = g.px + Math.cos(angle) * far;
    my[i] = g.py + Math.sin(angle) * far;
    mk[i] = roll < 0.45 ? 0 : roll < 0.75 ? 1 : roll < 0.95 ? 2 : 3;
    mhp[i] = KINDS[mk[i]].hp;
    hurt[i] = 0;
  };
  for (let i = 0; i < monsters; i++) spawn(i, true);

  const shoot = (angle, speed) => {
    if (bullets === BULLETS) return;
    bx[bullets] = g.px; by[bullets] = g.py;
    bvx[bullets] = Math.cos(angle) * speed; bvy[bullets] = Math.sin(angle) * speed;
    life[bullets] = 90; pierce[bullets] = 8; last[bullets++] = -1;
    g.shots++; g.shotsUnsaved++;
  };

  const kill = (i) => {
    const x = Math.round(mx[i]), y = Math.round(my[i]), soul = ++g.soulId;
    g.kills++;
    g.souls.set(soul, [x, y]);
    g.queue.push({ type: "kill", soul, data: [KINDS[mk[i]].name, x, y] });
    if (rnd() < 0.3) {
      const gem = { id: newId(), x, y, value: mk[i] + 1 };
      g.gems.push(gem);
      g.queue.push({ type: "gem", data: [gem.id, gem.value] });
    }
    spawn(i, false);
  };

  const cell = (x, y) => {
    const c = Math.floor((x - g.px) / CELL) + COLS / 2, r = Math.floor((y - g.py) / CELL) + ROWS / 2;
    return c < 0 || r < 0 || c >= COLS || r >= ROWS ? -1 : r * COLS + c;
  };

  function tick() {
    const t = g.step++;
    let dx = 0, dy = 0;
    if (opts.auto) { dx = Math.cos(t / 110); dy = Math.sin(t / 70); } else {
      dx = (keys.has("d") || keys.has("arrowright")) - (keys.has("a") || keys.has("arrowleft"));
      dy = (keys.has("s") || keys.has("arrowdown")) - (keys.has("w") || keys.has("arrowup"));
    }
    const length = Math.hypot(dx, dy) || 1;
    g.px += (dx / length) * 2.1; g.py += (dy / length) * 2.1;

    // Three arms of a spiral, an aimed spread, and a ring now and then.
    for (let a = 0; a < 8; a++) shoot(t * 0.07 + (a * Math.PI * 2) / 8, 6.5);
    if (t % 10 === 0) for (let a = -3; a <= 3; a++) shoot(Math.atan2(dy, dx) + a * 0.12, 9);
    if (t % 240 === 239) for (let a = 0; a < 220; a++) shoot((a * Math.PI * 2) / 220, 6 + (a % 3));

    // Against a person they get faster all the time. The autopilot's fight stays the same throughout.
    const rage = opts.auto ? 1 : 1 + t / 1200;
    grid.fill(-1);
    for (let i = 0; i < monsters; i++) {
      const kind = KINDS[mk[i]], toX = g.px - mx[i], toY = g.py - my[i], far = Math.hypot(toX, toY) || 1;
      if (far > 1150) { spawn(i, false); continue; }
      mx[i] += (toX / far) * kind.speed * rage; my[i] += (toY / far) * kind.speed * rage;
      if (hurt[i]) hurt[i]--;
      if (far < 22) { mx[i] -= (toX / far) * 30; my[i] -= (toY / far) * 30; if (!opts.invincible) g.hp -= opts.auto ? 1 : 5; }
      const at = cell(mx[i], my[i]);
      if (at < 0) { next[i] = -1; continue; }
      const other = grid[at];
      if (other >= 0) {
        const ox = mx[i] - mx[other], oy = my[i] - my[other], apart = Math.hypot(ox, oy) || 1;
        if (apart < 18) { mx[i] += (ox / apart) * 0.9 || 0.5; my[i] += (oy / apart) * 0.9; }
      }
      next[i] = other; grid[at] = i;
    }

    for (let b = 0; b < bullets; b++) {
      bx[b] += bvx[b]; by[b] += bvy[b];
      let gone = --life[b] === 0;
      const at = cell(bx[b], by[b]);
      for (let i = at < 0 ? -1 : grid[at]; i >= 0 && !gone; i = next[i]) {
        if (last[b] !== i && Math.abs(mx[i] - bx[b]) < 14 && Math.abs(my[i] - by[b]) < 14) {
          last[b] = i; hurt[i] = 4; gone = --pierce[b] === 0;
          if (--mhp[i] === 0) kill(i);
        }
      }
      if (gone) { bullets--; bx[b] = bx[bullets]; by[b] = by[bullets]; bvx[b] = bvx[bullets]; bvy[b] = bvy[bullets]; life[b] = life[bullets]; pierce[b] = pierce[bullets]; last[b] = last[bullets]; b--; }
    }

    g.gems = g.gems.filter((gem) => {
      const gx = g.px - gem.x, gy = g.py - gem.y, far = Math.hypot(gx, gy);
      if (far < 20) { g.gemsPicked++; g.queue.push({ type: "pick", data: gem.id }); return false; }
      if (far < 260) { gem.x += (gx / far) * 6; gem.y += (gy / far) * 6; }
      return true;
    });
    g.bullets = bullets;

    if (t % 60 === 30) Hologram.dispatchAction("checkpoint", "game", { run_id: runId, x: Math.round(g.px), y: Math.round(g.py), seconds: Math.floor(t / 60) });
    if ((opts.seconds && g.step >= opts.seconds * 60) || g.hp <= 0) { g.over = true; g.playedMs = performance.now() - g.startedAt; }
  }

  // What can go in one request goes, in order, and the next one waits for its answer.
  function send(now) {
    if (g.inFlight || now - g.lastSent < (opts.local ? LOCAL_GAP_MS : REQUEST_GAP_MS)) return;
    const size = Math.min(WRITES_PER_REQUEST, g.queue.length - g.head);
    if (size === 0) {
      if (g.over && !g.drained) { g.drained = true; g.drainedMs = now - g.startedAt; if (!opts.local) Hologram.dispatchAction("finish", "game", { run_id: runId }); }
      return;
    }
    const taken = g.queue.slice(g.head, g.head + size);
    g.head += size;
    const of = (type) => taken.filter((w) => w.type === type);
    const shots = g.shotsUnsaved;
    g.shotsUnsaved = 0;
    g.lastSent = now;
    g.inFlight = { sentAt: now, souls: of("kill").map((w) => w.soul), writes: size + 1, at: now - g.startedAt };
    Hologram.dispatchAction(opts.local ? "strike_local" : "strike", "game", { run_id: runId, kills: of("kill").map((w) => w.data), gems: of("gem").map((w) => w.data), picks: of("pick").map((w) => w.data), shots, together: opts.together });
  }

  function draw(now) {
    const ox = W / 2 - g.px, oy = H / 2 - g.py;
    ctx.fillStyle = "#0f172a"; ctx.fillRect(0, 0, W, H);
    ctx.strokeStyle = "#1e293b"; ctx.beginPath();
    for (let x = ((ox % 64) + 64) % 64; x < W; x += 64) { ctx.moveTo(x, 0); ctx.lineTo(x, H); }
    for (let y = ((oy % 64) + 64) % 64; y < H; y += 64) { ctx.moveTo(0, y); ctx.lineTo(W, y); }
    ctx.stroke();

    const put = (sprite, x, y) => {
      const sx = x + ox, sy = y + oy;
      if (sx > -30 && sy > -30 && sx < W + 30 && sy < H + 30) ctx.drawImage(sprite.bitmap, sx - sprite.half, sy - sprite.half);
    };
    ctx.globalAlpha = 0.55;
    for (const [x, y] of g.souls.values()) put(sprites.soul, x, y);
    ctx.globalAlpha = 1;
    for (const gem of g.gems) put(sprites.gem, gem.x, gem.y);
    for (let i = 0; i < monsters; i++) put(sprites[KINDS[mk[i]].name], mx[i], my[i] - (hurt[i] ? 3 : 0));
    for (let b = 0; b < bullets; b++) put(sprites.bolt, bx[b], by[b]);
    put(sprites.hero, g.px, g.py);
    hud(now);
  }

  function hud(now) {
    const seen = g.frames.slice(-30), fps = seen.length ? 1000 / (seen.reduce((a, b) => a + b, 0) / seen.length) : 0;
    const done = g.requests.slice(-8), ms = done.length ? done.reduce((a, r) => a + r.ms, 0) / done.length : 0;
    const waiting = g.inFlight ? now - g.inFlight.sentAt : 0, shown = Math.max(ms, waiting);
    ctx.fillStyle = "rgba(2,6,23,.82)"; ctx.fillRect(16, 16, 330, 214);
    ctx.font = "bold 20px system-ui"; ctx.fillStyle = mode.startsWith("SQLite") ? "#4ade80" : "#fb923c"; ctx.fillText(mode, 30, 44);
    ctx.font = "16px system-ui"; ctx.fillStyle = "#e2e8f0";
    const lines = [
      ["Time", `${(g.step / 60).toFixed(1)} s`], ["Kills", g.kills], ["Monsters / projectiles", `${monsters} / ${bullets}`],
      ["Frames a second", fps.toFixed(0)], ["Server answer", shown ? `${shown.toFixed(0)} ms` : "-"], ["Waiting to be saved", g.queue.length - g.head + (g.inFlight ? g.inFlight.writes - 1 : 0)],
    ];
    lines.forEach(([name, value], i) => {
      const hot = (i === 4 && shown > 500) || (i === 5 && value > 200);
      ctx.fillStyle = "#94a3b8"; ctx.fillText(name, 30, 74 + i * 24);
      ctx.fillStyle = hot ? "#f87171" : "#f8fafc"; ctx.textAlign = "right"; ctx.fillText(value, 332, 74 + i * 24); ctx.textAlign = "left";
    });
    ctx.fillStyle = "#334155"; ctx.fillRect(30, 212, 302, 8);
    ctx.fillStyle = "#f43f5e"; ctx.fillRect(30, 212, 3.02 * Math.max(0, g.hp), 8);
    if (g.over) {
      ctx.fillStyle = "rgba(2,6,23,.7)"; ctx.fillRect(0, H / 2 - 60, W, 120);
      ctx.fillStyle = "#f8fafc"; ctx.font = "bold 34px system-ui"; ctx.textAlign = "center";
      ctx.fillText(g.drained ? `Everything saved${opts.local ? " in the browser" : ""} ${(g.drainedMs / 1000).toFixed(1)} s after the start` : `Fight over - ${g.queue.length - g.head} writes still to save`, W / 2, H / 2 + 12);
      ctx.textAlign = "left";
    }
  }

  const down = (e) => { keys.add(e.key.toLowerCase()); if (e.key.startsWith("Arrow")) e.preventDefault(); };
  const up = (e) => keys.delete(e.key.toLowerCase());
  addEventListener("keydown", down); addEventListener("keyup", up);

  let drawn = performance.now(), owed = 0, sampled = 0;
  function frame(now) {
    if (g.stopped) { removeEventListener("keydown", down); removeEventListener("keyup", up); return; }
    const passed = now - drawn;
    drawn = now;
    if (!g.over) g.frames.push(passed);
    owed = Math.min(owed + passed, STEP * 6);
    while (owed >= STEP && !g.over) { tick(); owed -= STEP; }
    if (now - sampled > 250) { sampled = now; g.timeline.push([Math.round(now - g.startedAt), g.queue.length - g.head + (g.inFlight ? g.inFlight.writes - 1 : 0), g.kills]); }
    send(now);
    draw(now);
    requestAnimationFrame(frame);
  }
  requestAnimationFrame(frame);
}

// The answer to a request: the server's own time, and every database call it made with how long it took.
function saved(serverUs, calls) {
  const g = game, flight = g && g.inFlight;
  if (!flight) return;
  g.inFlight = null;
  flight.souls.forEach((soul) => g.souls.delete(soul));
  g.requests.push({ at: flight.at, ms: performance.now() - flight.sentAt, writes: flight.writes, serverMs: serverUs / 1000, calls });
}

function finished(summary) {
  if (game) Object.assign(game, { summary, landedMs: performance.now() - game.startedAt });
}

export default { finished, local, saved, saveLocally, start, steer };
