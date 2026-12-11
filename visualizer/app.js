// RunLog page: a front end over the data folder (see docs/DESIGN.md).
// Inside the app it talks to Swift through the bridge; an exported copy answers from data.js (read-only).

const BRIDGE = window.webkit?.messageHandlers?.api;
async function api(method, path, body) {
  if (BRIDGE) return JSON.parse(await BRIDGE.postMessage({ method, path, body: body ? JSON.stringify(body) : null }));
  if (window.STATIC && method === "GET" && path in window.STATIC) return structuredClone(window.STATIC[path]);
  throw new Error(window.STATIC ? "This is a read-only export." : "Open this page in the RunLog app.");
}

// ---------- state ----------
let STATE = null, ACTS = [], BYID = {}, RECORDS = { excluded: [] }, TRACKS = null;
let ERR = "", BUSY = "", MSG = "";
let UPDATE = null;               // checked once per launch: { current, latest, newer, url, notes }
let SPORT = localStorage.getItem("sport") || "run";
let PERIOD = "all";
let ACT_FILTER = "all", ACT_SORT = { key: "start", dir: -1 };
const DETAIL = {};               // id -> detail | "loading" | { error }
let MAPS = [];                   // Leaflet maps of the current view (removed at each render)
let AFTER = [];                  // functions to run once the view's HTML is in place
const RO = () => !!STATE?.readonly;

// ---------- formatting ----------
const esc = s => String(s ?? "").replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const n0 = new Intl.NumberFormat(undefined, { maximumFractionDigits: 0 });
const n1 = new Intl.NumberFormat(undefined, { minimumFractionDigits: 1, maximumFractionDigits: 1 });
const date = s => new Date(s);
const day = s => date(s).toLocaleDateString(undefined, { day: "numeric", month: "short", year: "numeric" });
const dayLong = s => date(s).toLocaleDateString(undefined, { weekday: "long", day: "numeric", month: "long", year: "numeric" });
const clock = s => date(s).toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" });
const MON = [...Array(12)].map((_, i) => new Date(2021, i, 1).toLocaleDateString(undefined, { month: "short" }));
function dur(s) {
  if (s == null || !isFinite(s)) return "–";
  s = Math.round(s);
  const h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60), x = s % 60;
  return h ? `${h}:${String(m).padStart(2, "0")}:${String(x).padStart(2, "0")}` : `${m}:${String(x).padStart(2, "0")}`;
}
const hours = s => `${n0.format(s / 3600)} h`;
const km = m => n1.format(m / 1000);
const kmBig = m => (m >= 1e6 ? n0 : n1).format(m / 1000);
// pace: runs per km, swims per 100 m
const paceUnit = sport => sport === "swim" ? "/100m" : "/km";
const pace = (secs, m, sport = SPORT) => m > 0 && secs > 0 ? dur(secs / (m / (sport === "swim" ? 100 : 1000))) : "–";
const distText = (m, sport) => sport === "swim" ? `${n0.format(m)} m` : `${km(m)} km`;
const ordinal = n => n === 1 ? "PB" : `#${n}`;
const median = a => { const s = a.slice().sort((x, y) => x - y); return s.length ? s[s.length >> 1] : null; };
const css = n => getComputedStyle(document.documentElement).getPropertyValue(n).trim();
const typeOf = a => a.sport === "swim" ? (a.env === "pool" ? "Pool" : "Open water") : a.manual ? "Manual" : a.env === "indoor" ? "Indoor" : "Outdoor";

// ---------- data ----------
async function load() {
  try {
    [STATE, ACTS, RECORDS] = await Promise.all([api("GET", "/api/state"), api("GET", "/api/activities"), api("GET", "/api/records")]);
    BYID = Object.fromEntries(ACTS.map(a => [a.id, a]));
    for (const a of ACTS) { a.t = date(a.start); a.year = a.t.getFullYear(); }
    TRACKS = null;
    for (const k of Object.keys(DETAIL)) delete DETAIL[k];
    computeRanks();
    ERR = "";
  } catch (e) { ERR = e.message; }
  render();
}
window.onDataChanged = load;

const sportActs = () => ACTS.filter(a => a.sport === SPORT);
const inPeriod = a => PERIOD === "all" || a.year === PERIOD;
const periodActs = () => sportActs().filter(inPeriod);
const distances = (sport = SPORT) => (sport === "swim" ? STATE.swim_distances : STATE.run_distances).map(([k, m]) => ({ key: k, m: +m }));
const yearsOf = list => [...new Set(list.map(a => a.year))].sort((a, b) => b - a);

function isExcluded(id, key) {
  return RECORDS.excluded.some(e => e.activity === id && (e.distance === key || e.distance === "all"));
}
/// Every run's fastest time over `key`, fastest first; one entry per run; excluded ones left out unless asked.
function efforts(key, { list = sportActs(), withExcluded = false } = {}) {
  return list.filter(a => a.be && a.be[key] && (withExcluded || !isExcluded(a.id, key)))
    .map(a => ({ a, secs: a.be[key][0], s: a.be[key][1], e: a.be[key][2] }))
    .sort((x, y) => x.secs - y.secs || x.a.start.localeCompare(y.a.start));
}
let RANKS = {};   // id -> [{key, rank}] for top-3 places (all time, current sport)
function computeRanks() {
  RANKS = {};
  for (const sport of ["run", "swim"]) {
    if (!STATE) continue;
    for (const { key } of distances(sport))
      efforts(key, { list: ACTS.filter(a => a.sport === sport) }).slice(0, 3)
        .forEach((x, i) => (RANKS[x.a.id] ||= []).push({ key, rank: i + 1 }));
  }
}
const rankBadges = a => (RANKS[a.id] || []).map(r => `<span class="badge${r.rank === 1 ? " pb" : ""}">${ordinal(r.rank)} ${esc(r.key)}</span>`).join("");
const segHref = (id, s, e) => `#/activity/${encodeURIComponent(id)}/seg/${Math.round(s)}-${Math.round(e)}`;

// ---------- actions ----------
async function act(label, fn, after) {
  BUSY = label; MSG = ""; render();
  try { const r = await fn(); ERR = ""; if (after) after(r); }
  catch (e) { ERR = e.message; }
  BUSY = "";
  await load();
}
window.actions = {
  installUpdate: () => act("Downloading and installing (RunLog will restart)", () => api("POST", "/api/update/install"), () => {}),
  openUpdate: () => api("POST", "/api/open", { url: UPDATE.url }),
  sync: () => act("Syncing", () => api("POST", "/api/sync"), r => MSG = r.report),
  importRuntastic: () => act("Importing", () => api("POST", "/api/import/runtastic"), r => {
    if (r.cancelled) return;
    const m = r.merge;
    MSG = `Imported ${r.folder.split("/").pop()}: ${m.new} new, ${m.updated} updated, ${m.same} already there.`
      + (Object.keys(r.skipped || {}).length ? ` Skipped other sports: ${Object.entries(r.skipped).map(([k, v]) => `type ${k} ×${v}`).join(", ")}.` : "");
  }),
  importHealth: () => act("Importing Apple Health (about 30 s)", () => api("POST", "/api/import/health"), r => {
    if (r.cancelled) return;
    const m = r.merge;
    MSG = `Imported ${r.folder.split("/").pop()}: ${m.new} new, ${m.updated} updated, ${m.same} already there`
      + (r.duplicates ? `, ${r.duplicates} duplicate${r.duplicates > 1 ? "s" : ""} skipped (the same session from another app)` : "") + "."
      + (Object.keys(r.skipped || {}).length ? ` Other workouts left out: ${Object.entries(r.skipped).sort((a, b) => b[1] - a[1]).map(([k, v]) => `${k} ${v}`).join(", ")}.` : "");
  }),
  importStrava: () => act("Importing Strava", () => api("POST", "/api/import/strava"), r => {
    if (r.cancelled) return;
    MSG = `Strava: ${r.matched} activities matched sessions here (names and shoes added; ${r.track} better tracks, ${r.heart_rate} with heart rate added)`
      + `, ${r.merge.new} new Strava-only session${r.merge.new === 1 ? "" : "s"}.`
      + (Object.keys(r.skipped || {}).length ? ` Other sports left out: ${Object.entries(r.skipped).map(([k, v]) => `${k} ${v}`).join(", ")}.` : "");
  }),
  importSmashrun: () => act("Importing Smashrun", () => api("POST", "/api/import/smashrun"), r => {
    if (r.cancelled) return;
    MSG = `Smashrun: ${r.matched} runs matched sessions here (${r.track} got their route and times, ${r.heart_rate} heart rate)`
      + `, ${r.merge.new} new Smashrun-only session${r.merge.new === 1 ? "" : "s"}.`;
  }),
  exportPage: () => act("Exporting", () => api("POST", "/api/export"), r => { if (!r.cancelled) MSG = `Exported to ${r.path}`; }),
  exclude: async (id, key) => {
    const a = BYID[id];
    const what = key === "all" ? "all personal bests" : `${key} personal bests`;
    const note = prompt(`Exclude the ${day(a.start)} ${a.sport} (${distText(a.dist, a.sport)}) from ${what}?\n\nReason (optional), e.g. GPS error:`, "");
    if (note === null) return;
    await act("Saving", () => api("POST", "/api/records/exclude", { activity: id, distance: key, note }));
  },
  restore: (id, key) => act("Saving", () => api("POST", "/api/records/restore", { activity: id, distance: key })),
};

// ---------- routing ----------
const route = () => (location.hash.replace(/^#\/?/, "") || "").split("/").map(decodeURIComponent);
addEventListener("hashchange", () => { render(); scrollTo(0, 0); });

function render() {
  for (const m of MAPS) m.remove();
  MAPS = []; AFTER = [];
  const el = document.getElementById("app");
  if (!STATE) { el.innerHTML = ERR ? `<div class="msg err">${esc(ERR)}</div>` : `<p class="busy">Loading…</p>`; return; }
  const [page, ...rest] = route();
  const views = { "": overview, activities, activity: session, records, intervals, heatmap, years, data: dataPage };
  const view = views[page] || overview;
  el.innerHTML = header(page) + (ERR ? `<div class="msg err">${esc(ERR)}</div>` : "") + (MSG ? `<div class="msg">${esc(MSG)}</div>` : "")
    + (BUSY ? `<div class="msg busy">${esc(BUSY)}…</div>` : "") + view(...rest);
  bind(el);
  for (const f of AFTER) try { f(); } catch (e) { console.error(e); }
}

function bind(root) {
  root.querySelectorAll("[data-go]").forEach(n => n.addEventListener("click", ev => {
    if (ev.target.closest("button,a")) return;
    location.hash = n.dataset.go;
  }));
  root.querySelectorAll("[data-sport]").forEach(b => b.onclick = () => { SPORT = b.dataset.sport; localStorage.setItem("sport", SPORT); render(); });
  root.querySelectorAll("[data-period]").forEach(b => b.onclick = () => { PERIOD = b.dataset.period === "all" ? "all" : +b.dataset.period; render(); });
  root.querySelectorAll("[data-act]").forEach(b => b.onclick = ev => {
    ev.stopPropagation();
    const f = window.actions[b.dataset.act];
    f && f(b.dataset.id, b.dataset.key);
  });
}

// ---------- header ----------
function header(page) {
  const g = STATE.git || {};
  const status = RO() ? `exported ${day(STATE.generated)}` : !g.repo ? "not in git" :
    [g.changes && `${g.changes} unsaved`, g.ahead && `${g.ahead} to push`, g.behind && `${g.behind} to pull`].filter(Boolean).join(", ") || "up to date";
  const tab = (p, label) => `<a href="#/${p}" class="${page === p || (p === "" && !page) || (p === "activities" && page === "activity") ? "on" : ""}">${label}</a>`;
  return `<div class="top"><h1>RunLog</h1>
      <div class="seg">${["run", "swim"].map(s => `<button data-sport="${s}" aria-pressed="${SPORT === s}">${s === "run" ? "Runs" : "Swims"}</button>`).join("")}</div>
      <div class="right"><span>${esc(status)}</span>${RO() ? "" : `<button data-act="sync" ${BUSY ? "disabled" : ""}>Sync</button>`}</div></div>
    ${UPDATE?.newer ? `<div class="card" style="margin:8px 0"><b>RunLog ${esc(UPDATE.latest)} is available</b> <span class="mu">(you have ${esc(UPDATE.current)})</span>${UPDATE.notes ? `<div class="mu" style="white-space:pre-wrap">${esc(UPDATE.notes)}</div>` : ""}
      ${UPDATE.download ? `<button data-act="installUpdate" ${BUSY ? "disabled" : ""}>Download &amp; Install</button>` : UPDATE.url ? `<button data-act="openUpdate">Release page</button>` : ""}</div>` : ""}
    <nav class="tabs">${tab("", "Overview")}${tab("activities", "Activities")}${tab("records", "Personal bests")}${tab("intervals", "Workouts")}${tab("heatmap", "Heatmap")}${tab("years", "Years")}${tab("data", "Data")}</nav>`;
}

function periodBar(extra = "") {
  const ys = yearsOf(sportActs());
  return `<div class="bar"><span class="sub">Period</span><div class="chips">${["all", ...ys].map(y =>
    `<button data-period="${y}" aria-pressed="${PERIOD === y}">${y === "all" ? "All time" : y}</button>`).join("")}</div>${extra}</div>`;
}

const tile = (l, v, n = "") => `<div class="card tile"><div class="l">${l}</div><div class="v">${v}</div><div class="n">${n}</div></div>`;
const emptySport = () => `<div class="card empty">${SPORT === "swim"
  ? "No swims yet. They will come from the Apple Health export (pool swims with 25 m lengths; sea swims count toward total distance only)."
  : "No runs yet. Import an export from the Data tab."}</div>`;

// ---------- overview ----------
function overview() {
  const list = periodActs();
  if (!sportActs().length) return periodBar() + emptySport();
  const dist = list.reduce((s, a) => s + a.dist, 0);
  const outdoor = list.filter(a => a.env === "outdoor" || a.env === "pool").reduce((s, a) => s + a.dist, 0);
  const time = list.reduce((s, a) => s + a.dur, 0);
  const longest = list.reduce((b, a) => !b || a.dist > b.dist ? a : b, null);
  const ivs = list.filter(a => a.iv).length, progs = list.filter(a => a.prog).length;
  const recent = list.slice().sort((a, b) => b.start.localeCompare(a.start)).slice(0, 8);
  AFTER.push(() => yoyChart(document.getElementById("yoy")), () => monthChart(document.getElementById("months"), list));
  return periodBar() + `<div class="tiles">
      ${tile("Total distance", `${kmBig(dist)} km`, SPORT === "swim" ? `pool ${kmBig(outdoor)} · open water ${kmBig(dist - outdoor)}` : `outdoor ${kmBig(outdoor)} · indoor ${kmBig(dist - outdoor)}`)}
      ${tile(SPORT === "swim" ? "Swims" : "Runs", n0.format(list.length), `${ivs} interval session${ivs === 1 ? "" : "s"} · ${progs} progression${progs === 1 ? "" : "s"}`)}
      ${tile("Time", hours(time), list.length ? `${distText(dist / list.length, SPORT)} per ${SPORT} on average` : "")}
      ${tile(`Longest ${SPORT}`, longest ? distText(longest.dist, SPORT) : "–", longest ? `<a href="#/activity/${encodeURIComponent(longest.id)}">${day(longest.start)}</a>` : "")}
    </div>
    <div class="card mb"><div class="hd"><h2>Personal bests</h2><a href="#/records" class="sub">All personal bests →</a></div>${pbCards(list)}</div>
    <div class="g2">
      <div class="card"><div class="hd"><h2>Year over year</h2><span class="sub">Distance accumulated through each year</span></div><div class="chart" id="yoy"></div></div>
      <div class="card"><div class="hd"><h2>Distance by month</h2><span class="sub">${PERIOD === "all" ? "Last 24 months with activity" : PERIOD}</span></div><div class="chart" id="months"></div></div>
    </div>
    <div class="card"><div class="hd"><h2>Recent</h2><a href="#/activities" class="sub">All activities →</a></div>${actTable(recent, false)}</div>`;
}

function pbCards(list) {
  return `<div class="pbcards">${distances().map(({ key }) => {
    const b = efforts(key, { list })[0];
    if (!b) return `<div class="pbc none"><div class="k">${esc(key)}</div><div class="t">–</div><div class="sub">not yet</div></div>`;
    return `<div class="pbc" data-go="${segHref(b.a.id, b.s, b.e)}"><div class="k">${esc(key)}</div><div class="t">${dur(b.secs)}</div>
      <div class="sub">${pace(b.secs, b.e - b.s)} ${paceUnit(SPORT)} · ${day(b.a.start)}</div></div>`;
  }).join("")}</div>`;
}

// ---------- activities ----------
const ACT_COLS = {
  start: a => a.start, type: a => typeOf(a), dist: a => a.dist, dur: a => a.dur, pace: a => a.dist ? a.dur / a.dist : 0,
  elev: a => a.elev ?? -1, hr: a => a.hr ? a.hr[0] : -1, iv: a => a.iv ? a.iv.label : a.prog ? a.prog.label : "", pb: a => -(RANKS[a.id] || []).length,
};
function activities() {
  let list = periodActs();
  const f = ACT_FILTER;
  if (f === "outdoor") list = list.filter(a => (a.env === "outdoor" || a.env === "pool") && !a.manual);
  if (f === "indoor") list = list.filter(a => a.env === "indoor" || a.env === "open_water" || a.manual);
  if (f === "intervals") list = list.filter(a => a.iv || a.prog);
  if (f === "pb") list = list.filter(a => RANKS[a.id]);
  const k = ACT_COLS[ACT_SORT.key], d = ACT_SORT.dir;
  list = list.slice().sort((a, b) => { const x = k(a), y = k(b); return (x < y ? -1 : x > y ? 1 : 0) * d || b.start.localeCompare(a.start); });
  const fl = [["all", "All"], ["outdoor", SPORT === "swim" ? "Pool" : "Outdoor"], ["indoor", SPORT === "swim" ? "Open water" : "Indoor & manual"], ["intervals", "Workouts"], ["pb", "Top 3 somewhere"]];
  AFTER.push(() => {
    document.querySelectorAll("[data-filter]").forEach(b => b.onclick = () => { ACT_FILTER = b.dataset.filter; render(); });
    document.querySelectorAll("th[data-sort]").forEach(th => th.onclick = () => {
      const key = th.dataset.sort;
      ACT_SORT = { key, dir: ACT_SORT.key === key ? -ACT_SORT.dir : (key === "type" || key === "iv" ? 1 : -1) }; render();
    });
  });
  if (!sportActs().length) return periodBar() + emptySport();
  return periodBar(`<div class="chips" style="margin-left:12px">${fl.map(([v, l]) => `<button data-filter="${v}" aria-pressed="${f === v}">${l}</button>`).join("")}</div>`)
    + `<div class="card"><div class="hd"><h2>${list.length} ${SPORT === "swim" ? "swims" : "runs"}</h2><span class="sub">${distText(list.reduce((s, a) => s + a.dist, 0), "run")}</span></div>${actTable(list, true)}</div>`;
}

function actTable(list, sortable) {
  if (!list.length) return `<div class="empty">Nothing here.</div>`;
  const th = (key, label, cls = "") => {
    const arrow = sortable && ACT_SORT.key === key ? (ACT_SORT.dir > 0 ? " ↑" : " ↓") : "";
    return `<th class="${cls}${sortable ? " sort" : ""}" ${sortable ? `data-sort="${key}"` : ""}>${label}${arrow}</th>`;
  };
  return `<div class="tw"><table><thead><tr>${th("start", "Date")}${th("type", "Type")}${th("dist", "Distance", "r")}${th("dur", "Time", "r")}
      ${th("pace", `Pace ${paceUnit(SPORT)}`, "r")}${th("elev", "Elev.", "r")}${th("hr", "HR", "r")}${th("iv", "Session")}${th("pb", "Records")}</tr></thead><tbody>
    ${list.map(a => `<tr class="link" data-go="#/activity/${encodeURIComponent(a.id)}">
      <td>${day(a.start)} <span class="mu">${clock(a.start)}</span></td><td>${typeOf(a)}</td>
      <td class="r">${distText(a.dist, a.sport)}</td><td class="r">${dur(a.dur)}</td><td class="r">${pace(a.dur, a.dist, a.sport)}</td>
      <td class="r">${a.elev != null ? n0.format(a.elev) + " m" : "–"}</td><td class="r">${a.hr ? a.hr[0] : "–"}</td>
      <td>${[a.name && !/^(Morning|Lunch|Afternoon|Evening|Night) (Run|Swim)$|^(Corsa|Nuotata) (mattutina|pomeridiana|serale|notturna|all'ora di pranzo)$/i.test(a.name) ? esc(a.name) : "", a.iv || a.prog ? `<span class="mu">${esc((a.iv || a.prog).label)}</span>` : ""].filter(Boolean).join(" · ")}</td><td>${rankBadges(a)}</td></tr>`).join("")}
    </tbody></table></div>`;
}

// ---------- one session ----------
function session(id, mode, arg) {
  const a = BYID[id];
  if (!a) return `<div class="msg err">No such activity.</div>`;
  const list = sportActs().slice().sort((x, y) => x.start.localeCompare(y.start));
  const i = list.indexOf(a), prev = list[i - 1], next = list[i + 1];
  const nav = `<div class="bar"><a href="#/activities">← Activities</a><span style="flex:1"></span>
      ${prev ? `<a href="#/activity/${encodeURIComponent(prev.id)}" title="Previous (←)">‹ ${day(prev.start)}</a>` : ""}
      ${next ? `<a href="#/activity/${encodeURIComponent(next.id)}" title="Next (→)">${day(next.start)} ›</a>` : ""}</div>`;
  KEYNAV = { prev: prev && `#/activity/${encodeURIComponent(prev.id)}`, next: next && `#/activity/${encodeURIComponent(next.id)}` };
  const d = DETAIL[id];
  if (!d) {
    DETAIL[id] = "loading";
    api("GET", `/api/activity/${encodeURIComponent(id)}`).then(r => DETAIL[id] = r, e => DETAIL[id] = { error: e.message }).then(() => { if (route()[1] === id) render(); });
  }
  // what to highlight: a segment (from a personal best) or the interval reps
  let hl = [], hlText = "";
  if (mode === "seg" && arg) { const [s, e] = arg.split("-").map(Number); hl = [[s, e]]; const k = (Object.entries(a.be || {}).find(([, v]) => Math.abs(v[1] - s) < 2 && Math.abs(v[2] - e) < 2) || [])[0]; hlText = k ? `Fastest ${k}: ${dur(a.be[k][0])}` : `${km(e - s)} km segment`; }
  if (mode === "reps" && a.iv) { hl = a.iv.reps.map(r => [r[0], r[1]]); hlText = a.iv.label; }
  if (mode === "reps" && a.prog) { hl = [[a.prog.start_m, a.prog.peak_m]]; hlText = a.prog.label; }

  const head = `<div class="hd" style="display:flex;align-items:baseline;gap:10px;flex-wrap:wrap;margin-bottom:10px">
      <h2 style="font-size:20px">${a.name ? `${esc(a.name)} · ` : ""}${a.sport === "swim" ? "Swim" : "Run"} · ${dayLong(a.start)}, ${clock(a.start)}</h2>
      <span class="tag">${typeOf(a)}</span>${a.gear ? `<span class="tag">${esc(a.gear)}</span>` : ""}${a.src === "strava" || a.src === "smashrun" ? `<span class="tag">${a.src === "strava" ? "Strava" : "Smashrun"} only</span>` : ""}${a.segs ? `<span class="tag">${a.segs} segments</span>` : ""}${a.iv || a.prog ? `<a class="tag" href="#/activity/${encodeURIComponent(a.id)}/reps">${esc((a.iv || a.prog).label)}</a>` : ""}${rankBadges(a)}</div>`;
  const movingNote = d && d.moving_time && Math.abs(d.moving_time - a.dur) > 60 ? `moving ${dur(d.moving_time)} by GPS` : "";
  const tiles = `<div class="tiles">${tile("Distance", distText(a.dist, a.sport))}${tile("Time", dur(a.dur), movingNote)}
      ${tile("Pace", `${pace(a.dur, a.dist, a.sport)} <span class="sub">${paceUnit(a.sport)}</span>`)}
      ${a.sport === "swim" && a.laps ? tile("Lengths", `${a.laps} <span class="sub">× ${n0.format(a.pool)} m</span>`, a.swolf ? `SWOLF ${n0.format(a.swolf)} avg` : "")
        : tile("Elevation gain", a.elev != null ? `${n0.format(a.elev)} m` : "–")}
      ${tile("Heart rate", a.hr ? `${a.hr[0]} <span class="sub">avg</span>` : "–", a.hr ? `max ${a.hr[1]}` : "")}</div>`;

  const detailReady = d && d !== "loading" && !d.error;
  const err = d?.error ? `<div class="msg err">${esc(d.error)}</div>` : "";
  if (!a.has_track) {
    if (detailReady && d.hr?.length) AFTER.push(() => hrTimeChart(d));
    const hrCard = detailReady && d.hr?.length ? `<div class="card mb"><div class="hd"><h3>Heart rate</h3></div><div class="chart" id="hrtchart"></div></div>` : "";
    if (a.sport === "swim" && a.laps) {
      return nav + head + tiles + err + `<div class="g21"><div class="stack">${detailReady ? lapsCard(d, a, hl) : `<div class="card"><p class="busy">Loading…</p></div>`}</div>
        <div class="stack">${sessionRecords(a)}</div></div>` + hrCard;
    }
    const why = a.manual ? "Entered by hand" : a.env === "indoor" ? "Indoor run" : a.sport === "swim" ? "No lengths recorded" : a.src === "health" ? "No GPS track in Apple Health (recorded by another app)" : "No GPS track";
    return nav + head + tiles + err + `<div class="card empty mb">${why}: it counts toward total distance only.</div>`
      + (detailReady && d.splits.length ? splitsCard(d, a) : "") + hrCard;
  }
  if (a.untimed) {
    if (detailReady) AFTER.push(() => sessionMap(d, []));
    return nav + head + tiles + err + `<div class="card mapcard mb"><div class="hd"><h3>Route</h3><span class="sub">route without times (written to Health by Strava): map and total distance only</span></div>
      <div class="map" id="smap">${detailReady ? "" : `<p class="busy" style="padding:12px">Loading…</p>`}</div></div>`;
  }
  if (detailReady) AFTER.push(() => sessionMap(d, hl), () => sessionCharts(d, a, hl));
  return nav + head + tiles + err
    + `<div class="g21">
      <div class="card mapcard"><div class="hd"><h3>Route</h3><span class="sub">${a.track_from ? `track from ${a.track_from === "strava" ? "Strava" : "Smashrun"} · ` : ""}${hl.length ? `<b style="color:var(--hl)">■</b> ${esc(hlText)} · <a href="#/activity/${encodeURIComponent(id)}">clear</a>` : a.glitches ? `${a.glitches} GPS glitch${a.glitches > 1 ? "es" : ""} ignored` : ""}</span></div>
        <div class="map" id="smap">${detailReady ? "" : `<p class="busy" style="padding:12px">Loading…</p>`}</div></div>
      <div class="stack">${sessionRecords(a)}${detailReady && d.segments ? segmentsCard(d, a) : ""}${a.iv ? sessionIntervals(a, mode === "reps") : ""}</div></div>
    <div class="card mb"><div class="hd"><h3>Pace</h3><span class="sub">smoothed over 30 s · faster is higher</span></div><div class="chart" id="pacechart"></div></div>
    ${detailReady && d.points.some(p => p[6] != null) ? `<div class="card mb"><div class="hd"><h3>Heart rate</h3></div><div class="chart" id="hrchart"></div></div>` : ""}
    ${detailReady && d.points.some(p => p[5] != null) ? `<div class="card mb"><div class="hd"><h3>Elevation</h3><span class="sub">GPS altitude</span></div><div class="chart" id="elechart"></div></div>` : ""}
    ${detailReady ? splitsCard(d, a) : ""}`;
}
let KEYNAV = null;
addEventListener("keydown", e => {
  if (route()[0] !== "activity" || !KEYNAV || e.target.closest("input,textarea")) return;
  if (e.key === "ArrowLeft" && KEYNAV.prev) location.hash = KEYNAV.prev;
  if (e.key === "ArrowRight" && KEYNAV.next) location.hash = KEYNAV.next;
});

function sessionRecords(a) {
  const ds = distances(a.sport).filter(({ key }) => a.be && a.be[key]);
  if (!ds.length) return `<div class="card"><h3>Personal bests</h3><div class="empty">Too short for any personal-best distance.</div></div>`;
  const allEx = isExcluded(a.id, "all") && RECORDS.excluded.some(e => e.activity === a.id && e.distance === "all");
  const rows = ds.map(({ key }) => {
    const [secs, s, e] = a.be[key];
    const ex = isExcluded(a.id, key);
    const rank = ex ? null : efforts(key).findIndex(x => x.a.id === a.id) + 1;
    const own = RECORDS.excluded.some(x => x.activity === a.id && x.distance === key);
    const btn = RO() ? "" : ex ? (own ? `<button class="small" data-act="restore" data-id="${esc(a.id)}" data-key="${esc(key)}">Restore</button>` : "")
      : `<button class="small" data-act="exclude" data-id="${esc(a.id)}" data-key="${esc(key)}" title="Leave this run out of the ${esc(key)} personal bests">Exclude</button>`;
    const fromWatch = a.be_watch?.includes(key) ? ` <span class="mu" title="The GPS lost the run here: time from the Watch's km splits">Watch splits</span>`
      : a.be_whole?.includes(key) ? ` <span class="mu" title="The ${a.sport}'s average pace: the fastest ${esc(key)} inside it was at least this fast">whole ${a.sport}</span>` : "";
    return `<tr class="link${ex ? " x" : ""}" data-go="${a.be_whole?.includes(key) ? `#/activity/${encodeURIComponent(a.id)}` : segHref(a.id, s, e)}"><td>${esc(key)}${fromWatch}</td><td class="r b">${dur(secs)}</td><td class="r">${pace(secs, e - s, a.sport)}</td>
      <td>${ex ? "excluded" : rank === 1 ? `<span class="badge pb">PB</span>` : `#${rank} <span class="mu">of ${efforts(key).length}</span>`}</td><td class="r">${btn}</td></tr>`;
  }).join("");
  return `<div class="card"><div class="hd"><h3>Personal bests in this ${a.sport}</h3>
      ${RO() ? "" : allEx ? `<button class="small" data-act="restore" data-id="${esc(a.id)}" data-key="all">Restore to all</button>`
      : `<button class="small" data-act="exclude" data-id="${esc(a.id)}" data-key="all" title="E.g. a GPS error or a ride in a car">Exclude from all</button>`}</div>
    <div class="sub" style="margin-bottom:6px">Fastest stretch of each distance in this ${a.sport}, and its place among all your ${a.sport}s. Click a row to see it ${a.has_track ? "on the map" : "in the lengths"}.</div>
    <div class="tw"><table><thead><tr><th>Distance</th><th class="r">Time</th><th class="r">Pace</th><th>Rank</th><th></th></tr></thead><tbody>${rows}</tbody></table></div></div>`;
}

function sessionIntervals(a, on) {
  const reps = a.iv.reps;
  return `<div class="card"><div class="hd"><h3>Intervals: ${esc(a.iv.label)}</h3>
      <a href="#/activity/${encodeURIComponent(a.id)}${on ? "" : "/reps"}" class="sub">${on ? "hide on map" : "show on map"}</a></div>
    <div class="tw"><table><thead><tr><th>#</th><th class="r">Distance</th><th class="r">Time</th><th class="r">Pace</th></tr></thead><tbody>
    ${reps.map((r, i) => `<tr class="link" data-go="${segHref(a.id, r[0], r[1])}"><td>${i + 1}</td><td class="r">${n0.format(r[1] - r[0])} m</td><td class="r">${dur(r[2])}</td>
      <td class="r b">${pace(r[2], r[1] - r[0])}</td></tr>`).join("")}
    </tbody></table></div><div class="sub" style="margin-top:6px">Median recovery between reps ${a.iv.rec_s ? dur(a.iv.rec_s) : "–"} · reps ${Math.round((a.iv.contrast - 1) * 100)} % faster than the jog between them. Detected automatically from the pace.</div></div>`;
}

function splitsCard(d, a) {
  if (!d.splits.length) return "";
  const paces = d.splits.map(([m, s], i) => s / ((m - (i ? d.splits[i - 1][0] : 0)) / 1000));
  const fastest = Math.min(...paces), slowest = Math.max(...paces);
  return `<div class="card"><div class="hd"><h3>Splits</h3><span class="sub">${d.splits_from === "watch" ? "per km, as the Watch split them (pauses left out)" : "per km, from the GPS track"}</span></div><div class="tw"><table>
    <thead><tr><th>Km</th><th class="r">Time</th><th class="r">Pace /km</th><th style="width:50%"></th></tr></thead><tbody>
    ${d.splits.map(([m, s], i) => {
      const len = m - (i ? d.splits[i - 1][0] : 0), p = paces[i];
      const w = 30 + 70 * (slowest > fastest ? (slowest - p) / (slowest - fastest) : 1);
      return `<tr><td>${len < 999 ? km(m) : Math.round(m / 1000)}</td><td class="r">${dur(s)}</td><td class="r ${p === fastest ? "b" : ""}">${dur(p)}</td>
        <td><div class="splitbar" style="width:${w.toFixed(0)}%"></div></td></tr>`;
    }).join("")}</tbody></table></div></div>`;
}

function segmentsCard(d, a) {
  const segs = d.segments, paces = segs.map(([s, e, t]) => t / ((e - s) / 1000));
  const fastest = Math.min(...paces);
  return `<div class="card"><div class="hd"><h3>Your segments</h3><span class="sub">marked on the Watch</span></div>
    <div class="tw"><table><thead><tr><th>#</th><th class="r">Distance</th><th class="r">Time</th><th class="r">Pace</th></tr></thead><tbody>
    ${segs.map(([s, e, t], i) => `<tr class="link" data-go="${segHref(a.id, s, e)}"><td>${i + 1}</td><td class="r">${km(e - s)} km</td><td class="r">${dur(t)}</td>
      <td class="r${paces[i] === fastest ? " b" : ""}">${pace(t, e - s, "run")}</td></tr>`).join("")}
    </tbody></table></div><div class="sub" style="margin-top:6px">Click a segment to see it on the map and the charts.</div></div>`;
}

const STROKES = ["–", "Mixed", "Freestyle", "Backstroke", "Breaststroke", "Butterfly", "Kickboard"];
/** Pool lengths grouped into sets (a rest over 5 s starts a new set). hl: [[start_m, end_m]] to highlight. */
function lapsCard(d, a, hl) {
  const L = d.laps || [], pool = a.pool || 25;
  const sets = [];
  L.forEach((l, i) => {
    const prev = L[i - 1], rest = prev ? l[0] - (prev[0] + prev[1]) : 0;
    if (!prev || rest > 5) sets.push({ rest: prev ? rest : 0, laps: [] });
    sets[sets.length - 1].laps.push({ i, l });
  });
  const inHl = i => hl.some(([s, e]) => i * pool >= s - 0.1 && (i + 1) * pool <= e + 0.1);
  const rows = sets.map((st, k) => {
    const first = st.laps[0].l, last = st.laps[st.laps.length - 1].l, m = st.laps.length * pool, t = last[0] + last[1] - first[0];
    const strokes = [...new Set(st.laps.map(x => x.l[2]))].map(x => STROKES[x] || "–").join(", ");
    return `<tr class="set"><td colspan="2">Set ${k + 1} · ${st.laps.length} × ${n0.format(pool)} m${st.rest ? ` <span class="mu">after ${dur(st.rest)} rest</span>` : ""}</td>
        <td class="r">${dur(t)}</td><td class="r">${pace(t, m, "swim")}</td><td>${esc(strokes)}</td><td></td></tr>`
      + st.laps.map(({ i, l }) => `<tr class="${inHl(i) ? "hl" : ""}"><td class="mu">${i + 1}</td><td class="r">${n0.format((i + 1) * pool)} m</td><td class="r">${dur(l[1])}</td>
        <td class="r">${pace(l[1], pool, "swim")}</td><td>${STROKES[l[2]] || "–"}</td><td class="r">${l[3] ? n0.format(l[3]) : ""}</td></tr>`).join("");
  }).join("");
  return `<div class="card"><div class="hd"><h3>Lengths</h3><span class="sub">${L.length} × ${n0.format(pool)} m in ${sets.length} set${sets.length > 1 ? "s" : ""}</span></div>
    <div class="tw"><table class="laps"><thead><tr><th>#</th><th class="r">At</th><th class="r">Time</th><th class="r">Pace /100m</th><th>Stroke</th><th class="r">SWOLF</th></tr></thead>
    <tbody>${rows}</tbody></table></div></div>`;
}

/** Heart rate over elapsed time, for sessions without a GPS track. */
function hrTimeChart(d) {
  const el = document.getElementById("hrtchart"); if (!el) return;
  // a gap over 2 minutes (heart rate under water arrives in bursts) breaks the line
  const pts = d.hr.flatMap(([t, v], i) => i && t - d.hr[i - 1][0] > 120 ? [[t / 60 - 0.01, null], [t / 60, v]] : [[t / 60, v]]);
  const maxMin = pts[pts.length - 1][0];
  const vs = pts.map(p => p[1]).filter(v => v != null), step = niceStep(maxMin, 8), ticks = [];
  for (let m = 0; m <= maxMin; m += step) ticks.push(m);
  chart(el, {
    height: 150, x: { min: 0, max: Math.max(1, maxMin), ticks, fmt: v => `${n0.format(v)} min` },
    y: { min: Math.floor(Math.min(...vs) / 10) * 10, max: Math.ceil(Math.max(...vs) / 10) * 10 + 5 },
    series: [{ name: "HR", color: css("--s2"), kind: "line", pts }],
    tip: x => { let best = pts[0]; for (const p of pts) if (p[1] != null && Math.abs(p[0] - x) < Math.abs(best[0] - x)) best = p; return `<div class="mu">${dur(best[0] * 60)}</div>` + tipRow(css("--s2"), `<b>${best[1]}</b> bpm`); },
  });
}

// ---------- maps ----------
const TILE = "https://tile.openstreetmap.org/{z}/{x}/{y}.png";
const ATTR = '&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> contributors';
let HOVER_MARK = null;
function sessionMap(d, hl) {
  const el = document.getElementById("smap");
  if (!el || !window.L) return;
  const map = L.map(el, { zoomControl: true, scrollWheelZoom: true });
  MAPS.push(map);
  L.tileLayer(TILE, { maxZoom: 19, attribution: ATTR }).addTo(map);
  const gps = d.points.filter(p => p[2] != null);
  if (gps.length < 2) { el.innerHTML = `<p class="empty" style="padding:12px">No GPS for this session.</p>`; return; }
  const ll = gps.map(p => [p[2], p[3]]);
  L.polyline(ll, { color: "#ffffff", weight: 7, opacity: 0.85 }).addTo(map);
  L.polyline(ll, { color: css("--s1"), weight: 4, opacity: 1 }).addTo(map);
  for (const [s, e] of hl) {
    const seg = gps.filter(p => p[0] >= s && p[0] <= e).map(p => [p[2], p[3]]);
    if (seg.length > 1) L.polyline(seg, { color: css("--hl"), weight: 6, opacity: 1 }).addTo(map);
  }
  // km marks
  let next = 1000;
  for (const p of gps) if (p[0] >= next) {
    L.circleMarker([p[2], p[3]], { radius: 7, color: "#fff", weight: 2, fillColor: "#1d1d1b", fillOpacity: 1 })
      .bindTooltip(`${next / 1000} km`, { direction: "top" }).addTo(map);
    next += 1000;
  }
  L.circleMarker(ll[0], { radius: 6, color: "#fff", weight: 2, fillColor: "#00a888", fillOpacity: 1 }).bindTooltip("Start").addTo(map);
  L.circleMarker(ll[ll.length - 1], { radius: 6, color: "#fff", weight: 2, fillColor: "#b3261e", fillOpacity: 1 }).bindTooltip("Finish").addTo(map);
  HOVER_MARK = L.circleMarker(ll[0], { radius: 7, color: "#1d1d1b", weight: 3, fillColor: "#fff", fillOpacity: 1, opacity: 0 }).addTo(map);
  const focus = hl.length ? gps.filter(p => hl.some(([s, e]) => p[0] >= s - 50 && p[0] <= e + 50)).map(p => [p[2], p[3]]) : ll;
  map.fitBounds(L.latLngBounds(focus.length > 1 ? focus : ll), { padding: [24, 24] });
}
function hoverAt(d, distM) {
  if (!HOVER_MARK) return;
  if (distM == null) { HOVER_MARK.setStyle({ opacity: 0, fillOpacity: 0 }); return; }
  let lo = 0, hi = d.points.length - 1;
  while (lo < hi) { const m = (lo + hi) >> 1; if (d.points[m][0] < distM) lo = m + 1; else hi = m; }
  const p = d.points[lo];
  if (p[2] == null) { HOVER_MARK.setStyle({ opacity: 0, fillOpacity: 0 }); return; }
  HOVER_MARK.setLatLng([p[2], p[3]]).setStyle({ opacity: 1, fillOpacity: 1 });
}

function heatmap() {
  const list = periodActs().filter(a => a.has_track);
  if (!TRACKS) api("GET", "/api/tracks").then(t => { TRACKS = t; if (route()[0] === "heatmap") render(); }, e => { ERR = e.message; render(); });
  AFTER.push(() => drawHeat(list));
  return periodBar(`<span class="sub" style="margin-left:auto">${list.length} ${SPORT === "swim" ? "swims" : "runs"} with GPS · brighter = more often</span>`)
    + `<div class="card"><div class="map tall heat" id="hmap">${TRACKS ? "" : `<p class="busy" style="padding:12px;color:#999">Loading tracks…</p>`}</div></div>`;
}
function drawHeat(list) {
  const el = document.getElementById("hmap");
  if (!el || !TRACKS || !window.L) return;
  el.innerHTML = "";
  const map = L.map(el, { preferCanvas: true });
  MAPS.push(map);
  L.tileLayer(TILE, { maxZoom: 19, attribution: ATTR, className: "dark-tiles" }).addTo(map);
  const renderer = L.canvas({ padding: 0.5 });
  renderer.on("update", () => { if (renderer._ctx) renderer._ctx.globalCompositeOperation = "lighter"; });   // overlaps glow
  const tracks = list.map(a => TRACKS[a.id]).filter(t => t && t.length > 1);
  if (!tracks.length) { map.setView([43.87, 10.25], 11); return; }
  for (const t of tracks) L.polyline(t, { renderer, color: "#ff7a2f", weight: 2, opacity: 0.32, interactive: false }).addTo(map);
  // frame where most activities start; far-away trips stay reachable by zooming out
  const med = arr => arr.slice().sort((x, y) => x - y)[arr.length >> 1];
  const lat0 = med(tracks.map(t => t[0][0])), lon0 = med(tracks.map(t => t[0][1]));
  const near = tracks.filter(t => Math.abs(t[0][0] - lat0) < 0.25 && Math.abs(t[0][1] - lon0) < 0.35);
  const pts = near.flat(), q = (arr, f) => arr.slice().sort((x, y) => x - y)[Math.floor(f * (arr.length - 1))];
  const la = pts.map(p => p[0]), lo = pts.map(p => p[1]);
  map.fitBounds([[q(la, 0.01), q(lo, 0.01)], [q(la, 0.99), q(lo, 0.99)]], { padding: [20, 20] });
}

// ---------- personal bests ----------
function records(selKey) {
  if (!sportActs().length) return periodBar() + emptySport();
  const ds = distances();
  const list = periodActs();
  const key = ds.some(d => d.key === selKey) ? selKey : (ds.find(d => efforts(d.key, { list }).length) || ds[0]).key;
  const all = efforts(key, { list });
  const top = all.slice(0, 15);
  const left = `<div class="card dlist">${ds.map(d => {
    const b = efforts(d.key, { list })[0];
    return `<a href="#/records/${encodeURIComponent(d.key)}" class="${d.key === key ? "on" : ""}${b ? "" : " none"}"><span>${esc(d.key)}</span><span class="t">${b ? dur(b.secs) : "–"}</span></a>`;
  }).join("")}</div>`;
  const m = ds.find(d => d.key === key).m;
  const rows = top.map((x, i) => `<tr class="link" data-go="${x.a.be_whole?.includes(key) ? `#/activity/${encodeURIComponent(x.a.id)}` : segHref(x.a.id, x.s, x.e)}">
      <td>${i === 0 ? `<span class="badge pb">PB</span>` : i + 1}</td><td class="r b">${dur(x.secs)}</td><td class="r">${pace(x.secs, m)} <span class="mu">${paceUnit(SPORT)}</span></td>
      <td>${day(x.a.start)}${x.a.be_watch?.includes(key) ? ` <span class="mu" title="GPS lost: time from the Watch's km splits">· Watch splits</span>` : x.a.be_whole?.includes(key) ? ` <span class="mu" title="The ${x.a.sport}'s average pace: the fastest ${esc(key)} inside it was at least this fast">· whole ${x.a.sport}</span>` : ""}</td><td class="r mu">${distText(x.a.dist, x.a.sport)} ${x.a.sport}</td><td>${x.a.iv ? `<span class="mu">${esc(x.a.iv.label)}</span>` : ""}</td>
      <td class="r">${RO() ? "" : `<button class="small" data-act="exclude" data-id="${esc(x.a.id)}" data-key="${esc(key)}" title="Leave this run out of the ${esc(key)} personal bests">Exclude</button>`}</td></tr>`).join("");
  const ex = RECORDS.excluded.filter(e => (e.distance === key || e.distance === "all") && BYID[e.activity] && BYID[e.activity].sport === SPORT && BYID[e.activity].be?.[key]);
  const exRows = ex.map(e => { const a = BYID[e.activity], v = a.be[key]; return `<tr class="link x" data-go="${segHref(a.id, v[1], v[2])}">
      <td>${dur(v[0])}</td><td>${day(a.start)}</td><td>${e.distance === "all" ? "all distances" : esc(key)}</td><td class="wrap">${esc(e.note || "")}</td>
      <td class="r">${RO() ? "" : `<button class="small" data-act="restore" data-id="${esc(a.id)}" data-key="${esc(e.distance)}">Restore</button>`}</td></tr>`; }).join("");
  // best per year
  const ys = yearsOf(sportActs());
  const perYear = ys.map(y => ({ y, b: efforts(key, { list: sportActs().filter(a => a.year === y) })[0] })).filter(r => r.b);
  AFTER.push(() => progressionChart(document.getElementById("prog"), key));
  return periodBar() + `<div class="g12"><div>${left}</div><div class="stack">
      <div class="card"><div class="hd"><h2>${esc(key)} personal bests${PERIOD === "all" ? "" : ` in ${PERIOD}`}</h2>
        <span class="sub">${all.length} ${SPORT}s long enough · fastest ${esc(key)} stretch inside each</span></div>
        ${top.length ? `<div class="tw"><table><thead><tr><th>Rank</th><th class="r">Time</th><th class="r">Pace</th><th>Date</th><th class="r">Whole ${SPORT}</th><th>Session</th><th></th></tr></thead><tbody>${rows}</tbody></table></div>`
          : `<div class="empty">No ${SPORT} long enough yet.</div>`}</div>
      <div class="g2" style="margin-bottom:0">
        <div class="card"><div class="hd"><h3>Progression</h3><span class="sub">all time</span></div><div class="chart" id="prog"></div></div>
        <div class="card"><div class="hd"><h3>Best each year</h3></div>${perYear.length ? `<div class="tw"><table><thead><tr><th>Year</th><th class="r">Time</th><th class="r">Pace</th><th>Date</th></tr></thead><tbody>
          ${perYear.map(({ y, b }) => `<tr class="link" data-go="${segHref(b.a.id, b.s, b.e)}"><td>${y}</td><td class="r b">${dur(b.secs)}</td><td class="r">${pace(b.secs, m)}</td><td>${day(b.a.start)}</td></tr>`).join("")}
          </tbody></table></div>` : `<div class="empty">–</div>`}</div></div>
      <div class="card"><div class="hd"><h3>Excluded</h3><span class="sub">left out of the ${esc(key)} personal bests</span></div>
        ${exRows ? `<div class="tw"><table><thead><tr><th>Time</th><th>Date</th><th>From</th><th>Reason</th><th></th></tr></thead><tbody>${exRows}</tbody></table></div>`
          : `<div class="sub">None. Use Exclude on a row (or on a session page) to leave out a ${SPORT} with a GPS error.</div>`}</div>
    </div></div>`;
}

// ---------- intervals ----------
const FOLD_OPEN = new Set(JSON.parse(localStorage.getItem("workoutsOpen") || "[]"));
function intervals() {
  if (!sportActs().length) return periodBar() + emptySport();
  const acts = periodActs();
  const paceOf = reps => { const t = reps.reduce((s, r) => s + r[2], 0), m = reps.reduce((s, r) => s + r[1] - r[0], 0); return t / (m / 1000); };
  // one card per rep range, each session in exactly one: its typical rep (median length) under 400 m, 400–800 m
  // (800 excluded), or else the closest of 1 km, 1.6 km, 2 km
  const BUCKETS = ["Under 400 m reps", "400–800 m reps", "1 km reps", "1.6 km reps", "2 km reps"];
  const bucket = m => m < 400 ? 0 : m < 800 ? 1 : [1000, 1600, 2000].reduce((b, x, i) => Math.abs(x - m) < Math.abs([1000, 1600, 2000][b - 2] - m) ? i + 2 : b, 2);
  const groups = {};
  for (const a of acts.filter(a => a.iv)) {
    const lens = a.iv.reps.map(r => r[3] ?? r[1] - r[0]).sort((x, y) => x - y);
    (groups[bucket(lens[Math.floor((lens.length - 1) / 2)])] ||= []).push({ a, reps: a.iv.reps });
  }
  const card = (title, rows) => {
    const best = rows.reduce((b, x) => !b || paceOf(x.reps) < paceOf(b.reps) ? x : b, null);
    return `<details class="card mb fold" data-fold="${esc(title)}" ${FOLD_OPEN.has(title) ? "open" : ""}><summary class="hd"><h2>${esc(title)}</h2><span class="sub">${rows.length} session${rows.length > 1 ? "s" : ""} · best average ${dur(paceOf(best.reps))} /km (${day(best.a.start)})</span></summary>
      <div class="tw"><table><thead><tr><th>Date</th><th>Session</th><th>Rep paces /km</th><th class="r">Average</th><th class="r">Recovery</th><th class="r">Whole run</th></tr></thead><tbody>
      ${rows.sort((x, y) => y.a.start.localeCompare(x.a.start)).map(({ a, reps }) => `<tr class="link" data-go="#/activity/${encodeURIComponent(a.id)}/reps">
        <td>${day(a.start)}</td><td>${esc(a.iv.label)}${a.iv.from_segs ? ` <span class="mu" title="Reps are the segments you marked on the Watch">· segments</span>` : ""}</td><td class="reps">${reps.map(r => dur(r[2] / ((r[1] - r[0]) / 1000))).join(" · ")}</td>
        <td class="r b">${dur(paceOf(reps))}</td><td class="r">${a.iv.rec_s ? dur(a.iv.rec_s) : "–"}</td><td class="r">${distText(a.dist, a.sport)}</td></tr>`).join("")}
      </tbody></table></div></details>`;
  };
  const progs = acts.filter(a => a.prog).sort((x, y) => y.start.localeCompare(x.start));
  const progCard = progs.length ? `<details class="card mb fold" data-fold="Progressions" ${FOLD_OPEN.has("Progressions") ? "open" : ""}><summary class="hd"><h2>Progressions</h2><span class="sub">${progs.length} session${progs.length > 1 ? "s" : ""} · pace building steadily, then easing off</span></summary>
      <div class="tw"><table><thead><tr><th>Date</th><th class="r">Start</th><th class="r">Peak</th><th class="r">Build-up</th><th class="r">Whole run</th></tr></thead><tbody>
      ${progs.map(a => `<tr class="link" data-go="#/activity/${encodeURIComponent(a.id)}/reps">
        <td>${day(a.start)}</td><td class="r">${dur(a.prog.from_s)}</td><td class="r b">${dur(a.prog.to_s)}</td>
        <td class="r">${km(a.prog.peak_m - a.prog.start_m)} km</td><td class="r">${distText(a.dist, a.sport)}</td></tr>`).join("")}
      </tbody></table></div></details>` : "";
  // cards start folded; which ones you opened is remembered
  AFTER.push(() => document.querySelectorAll("details[data-fold]").forEach(d => d.ontoggle = () => {
    FOLD_OPEN[d.open ? "add" : "delete"](d.dataset.fold); localStorage.setItem("workoutsOpen", JSON.stringify([...FOLD_OPEN]));
  }));
  const body = Object.keys(groups).map(Number).sort((x, y) => x - y).map(b => card(BUCKETS[b], groups[b])).join("") + progCard;
  return periodBar() + (body || `<div class="card empty">No interval sessions or progressions detected${PERIOD === "all" ? "" : ` in ${PERIOD}`}.</div>`)
    + `<p class="sub">Found from the pace alone, or from the segments you marked on the Watch when you marked each rep. Intervals: at least three reps clearly faster than the recoveries (steady runs with walk breaks are not counted), grouped by their typical rep: under 400 m, 400–800 m, else the closest of 1 km, 1.6 km, 2 km. Progressions: the pace builds steadily over at least half the run (not just an easy first km), then eases off.</p>`;
}

// ---------- years ----------
function years() {
  const all = sportActs();
  if (!all.length) return emptySport();
  const ys = yearsOf(all);
  const yearRow = (label, list, cls = "") => {
    const dist = list.reduce((s, a) => s + a.dist, 0);
    const main = list.filter(a => a.env === "outdoor" || a.env === "pool");
    const gps = main.filter(a => a.has_track && !a.manual);
    const gd = gps.reduce((s, a) => s + a.dist, 0), gt = gps.reduce((s, a) => s + a.dur, 0);
    const md = main.reduce((s, a) => s + a.dist, 0);
    return `<tr class="${cls}"><td>${label}</td><td class="r">${list.length}</td><td class="r b">${kmBig(dist)}</td><td class="r">${kmBig(md)}</td><td class="r">${kmBig(dist - md)}</td>
      <td class="r">${hours(list.reduce((s, a) => s + a.dur, 0))}</td><td class="r">${pace(gt, gd)}</td><td class="r">${distText(Math.max(0, ...list.map(a => a.dist)), SPORT)}</td>
      <td class="r">${list.filter(a => a.iv).length}</td></tr>`;
  };
  // month heat table
  const byYM = {};
  for (const a of all) byYM[`${a.year}-${a.t.getMonth()}`] = (byYM[`${a.year}-${a.t.getMonth()}`] || 0) + a.dist;
  const vals = Object.values(byYM), max = Math.max(...vals, 1);
  const shade = v => { if (!v) return ""; const step = Math.min(7, 1 + Math.floor(v / max * 6.999)); return `background:var(--seq${step});color:${step >= 4 ? "#fff" : "var(--ink)"}`; };
  const heat = `<div class="tw heat"><table><thead><tr><th>Year</th>${MON.map(m => `<th class="r">${m}</th>`).join("")}<th class="r">Total</th></tr></thead><tbody>
    ${ys.map(y => `<tr><td>${y}</td>${MON.map((_, m) => { const v = byYM[`${y}-${m}`] || 0; return `<td class="c" style="${shade(v)}" title="${MON[m]} ${y}: ${km(v)} km">${v ? n0.format(v / 1000) : ""}</td>`; }).join("")}
      <td class="r b">${kmBig(all.filter(a => a.year === y).reduce((s, a) => s + a.dist, 0))}</td></tr>`).join("")}</tbody></table></div>`;
  const ds = distances();
  const matrix = `<div class="tw"><table><thead><tr><th>Distance</th>${ys.map(y => `<th class="r">${y}</th>`).join("")}</tr></thead><tbody>
    ${ds.map(({ key }) => { const pb = efforts(key)[0]; return `<tr><td><a href="#/records/${encodeURIComponent(key)}">${esc(key)}</a></td>${ys.map(y => {
      const b = efforts(key, { list: all.filter(a => a.year === y) })[0];
      if (!b) return `<td class="r mu">–</td>`;
      const isPb = pb && b.a.id === pb.a.id;
      return `<td class="r ${isPb ? "b" : ""}"><a href="${segHref(b.a.id, b.s, b.e)}" style="color:inherit">${dur(b.secs)}</a>${isPb ? ` <span class="badge pb">PB</span>` : ""}</td>`;
    }).join("")}</tr>`; }).join("")}</tbody></table></div>`;
  AFTER.push(() => cumChart(document.getElementById("cum")));
  return `<div class="card mb" style="margin-top:12px"><div class="hd"><h2>By year</h2><span class="sub">pace over ${SPORT === "swim" ? "pool swims" : "outdoor GPS runs"}</span></div><div class="tw"><table>
      <thead><tr><th>Year</th><th class="r">${SPORT === "swim" ? "Swims" : "Runs"}</th><th class="r">km</th><th class="r">${SPORT === "swim" ? "Pool" : "Outdoor"}</th><th class="r">${SPORT === "swim" ? "Open water" : "Indoor"}</th>
      <th class="r">Time</th><th class="r">Avg pace</th><th class="r">Longest</th><th class="r">Interval sessions</th></tr></thead>
      <tbody>${ys.map(y => yearRow(y, all.filter(a => a.year === y))).join("")}${yearRow("All time", all, "b")}</tbody></table></div></div>
    <div class="card mb"><div class="hd"><h2>Cumulative distance</h2><span class="sub">all ${SPORT}s, indoor included</span></div><div class="chart" id="cum"></div></div>
    <div class="card mb"><div class="hd"><h2>Kilometres by month</h2><span class="sub">darker = more</span></div>${heat}</div>
    <div class="card"><div class="hd"><h2>Personal bests by year</h2><span class="sub">fastest each year · <span class="badge pb">PB</span> all-time best</span></div>${matrix}</div>`;
}

// ---------- data ----------
function dataPage() {
  const g = STATE.git || {};
  if (RO()) return `<div class="card" style="margin-top:12px"><h2>Read-only export</h2><p>Made ${esc(new Date(STATE.generated).toLocaleString())} from RunLog. Import, exclusions and Sync are in the app.</p></div>`;
  return `<div class="g2" style="margin-top:12px">
    <div class="card"><h2>Import</h2>
      <p class="sub">Imports are merged: activities already there are skipped, so importing the same export again changes nothing. Each import is committed.</p>
      <dl style="margin:10px 0"><dt>Apple Health</dt><dd>On the iPhone: Health → your picture → Export All Health Data, then AirDrop the zip to this Mac.
        Runs and swims come with the Watch's splits, your marked segments and every pool length.
        <div style="margin-top:6px"><button data-act="importHealth" ${BUSY ? "disabled" : ""}>Import Apple Health Export…</button></div></dd>
      <dt>Strava</dt><dd>The archive from strava.com → Settings → My Account → Request Your Archive (folder or zip).
        Adds names and shoes, and fills what Health misses: routes without times, GPS lost mid-run, missing heart rate.
        <div style="margin-top:6px"><button data-act="importStrava" ${BUSY ? "disabled" : ""}>Import Strava Archive…</button></div></dd>
      <dt>Nike Run Club</dt><dd>Through <a href="https://smashrun.com" target="_blank">Smashrun</a>: connect Nike there, then export all runs as TCX (folder or zip).
        Gives the 2019–2021 Nike runs their route, times and heart rate, and your notes as names.
        <div style="margin-top:6px"><button data-act="importSmashrun" ${BUSY ? "disabled" : ""}>Import Smashrun Export…</button></div></dd>
      <dt>Runtastic</dt><dd>adidas Running export folder (with Sport-sessions). <button data-act="importRuntastic" ${BUSY ? "disabled" : ""}>Import Runtastic Export…</button></dd></dl></div>
    <div class="card"><h2>Data folder</h2><dl>
      <dt>Folder</dt><dd>${esc(STATE.data_root)}</dd>
      <dt>Git</dt><dd>${g.repo ? `branch ${esc(g.branch || "")} · ${[g.changes && `${g.changes} unsaved`, g.ahead && `${g.ahead} to push`, g.behind && `${g.behind} to pull`].filter(Boolean).join(", ") || "up to date"}` : "not a git checkout"}</dd>
      <dt>Last change</dt><dd>${g.last_commit ? esc(new Date(g.last_commit).toLocaleString()) : "–"}</dd>
      <dt>Activities</dt><dd>${STATE.activities}</dd>
      <dt>Excluded</dt><dd>${RECORDS.excluded.length} personal-best exclusion${RECORDS.excluded.length === 1 ? "" : "s"}</dd></dl>
      <p class="sub">Every change is committed at once; <b>Sync</b> pulls and pushes it to your private data repository on GitHub (RunLog → Data Repository…).</p>
      <button data-act="sync" ${BUSY ? "disabled" : ""}>Sync</button></div>
    <div class="card"><h2>Export for phone</h2><p class="sub">Writes a read-only copy of this page with all the data inside (a folder with index.html). Open it in any browser; maps need the internet.
      It contains your GPS tracks: keep it private.</p><button data-act="exportPage" ${BUSY ? "disabled" : ""}>Export Page…</button></div>
  </div>`;
}

// ---------- charts ----------
function niceTimeStep(span, n) {
  const raw = span / n;
  return [5, 10, 15, 20, 30, 60, 120, 300, 600, 900, 1800, 3600].find(s => s >= raw) || 3600;
}
function niceStep(span, n) {
  const raw = span / n, p = Math.pow(10, Math.floor(Math.log10(raw || 1)));
  return [1, 2, 2.5, 5, 10].map(m => m * p).find(s => s >= raw);
}
/// A small SVG chart: series of kind "step" | "line" | "dots" | "area", one y axis, hover crosshair and tooltip.
/// cfg: { height, x: {min, max, ticks, fmt}, y: {min, max, step, invert, fmt}, series: [{name, color, kind, width, pts: [[x, y, info]]}],
///        bands: [[x0, x1]], tip(x, vals) -> html, onHover(x|null) }
function chart(el, cfg) {
  if (!el) return;
  const W = Math.max(280, el.clientWidth), H = cfg.height || 220;
  const M = { l: 46, r: cfg.labels ? 46 : 12, t: 10, b: 24 };
  const ys = cfg.series.flatMap(s => s.pts.map(p => p[1])).filter(v => v != null);
  let y0 = cfg.y?.min ?? Math.min(0, ...ys), y1 = cfg.y?.max ?? Math.max(1, ...ys);
  const step = cfg.y?.step || niceStep(y1 - y0, 4);
  if (cfg.y?.min == null) y0 = Math.floor(y0 / step) * step;
  if (cfg.y?.max == null) y1 = Math.ceil(y1 / step) * step;
  if (y1 === y0) y1 = y0 + step;
  const { min: x0, max: x1 } = cfg.x;
  const X = x => M.l + (x - x0) / (x1 - x0 || 1) * (W - M.l - M.r);
  const Y = y => { const f = (Math.min(y1, Math.max(y0, y)) - y0) / (y1 - y0); return cfg.y?.invert ? M.t + f * (H - M.t - M.b) : H - M.b - f * (H - M.t - M.b); };
  const yf = cfg.y?.fmt || (v => n0.format(v));
  let g = "";
  for (const [a, b] of cfg.bands || []) g += `<rect x="${X(a)}" y="${M.t}" width="${Math.max(1, X(b) - X(a))}" height="${H - M.t - M.b}" fill="${css("--hl")}" opacity="0.16"/>`;
  for (let v = y0; v <= y1 + 1e-9; v += step)
    g += `<line x1="${M.l}" x2="${W - M.r}" y1="${Y(v)}" y2="${Y(v)}" stroke="${v === y0 && !cfg.y?.invert ? css("--axis") : css("--grid")}"/><text x="${M.l - 6}" y="${Y(v) + 4}" text-anchor="end">${yf(v)}</text>`;
  for (const x of cfg.x.ticks || []) g += `<text x="${X(x)}" y="${H - 6}" text-anchor="middle">${cfg.x.fmt(x)}</text>`;
  let p = "";
  for (const s of cfg.series) {
    if (s.kind === "dots") {
      p += s.pts.map(q => `<circle cx="${X(q[0]).toFixed(1)}" cy="${Y(q[1]).toFixed(1)}" r="4" fill="${s.color}" stroke="${css("--s")}" stroke-width="1.5" opacity="0.9"/>`).join("");
      continue;
    }
    let d = "", pen = false;
    for (const q of s.pts) {
      if (q[1] == null) { pen = false; continue; }
      const px = X(q[0]).toFixed(1), py = Y(q[1]).toFixed(1);
      d += !pen ? `M${px},${py}` : s.kind === "step" ? `H${px}V${py}` : `L${px},${py}`;
      pen = true;
    }
    if (s.kind === "area" && s.pts.length) {
      const base = Y(y0), first = s.pts.find(q => q[1] != null), last = [...s.pts].reverse().find(q => q[1] != null);
      p += `<path d="${d}L${X(last[0])},${base}L${X(first[0])},${base}Z" fill="${s.color}" opacity="0.18"/>`;
    }
    p += `<path d="${d}" fill="none" stroke="${s.color}" stroke-width="${s.width || 2}" stroke-linejoin="round"/>`;
    if (cfg.labels && s.label) { const last = [...s.pts].reverse().find(q => q[1] != null); p += `<text class="dl" x="${X(last[0]) + 5}" y="${Y(last[1]) + 4}">${esc(s.label)}</text>`; }
  }
  const legend = cfg.legend ? `<div class="legend">${cfg.legend.map(([n, c, dot]) => `<span><i class="${dot ? "dot" : ""}" style="background:${c}"></i>${esc(n)}</span>`).join("")}</div>` : "";
  el.innerHTML = `${legend}<svg viewBox="0 0 ${W} ${H}" height="${H}">${g}${p}
    <line class="xh" y1="${M.t}" y2="${H - M.b}" stroke="${css("--axis")}" visibility="hidden"/><g class="dots"></g>
    <rect class="hit" x="${M.l}" y="0" width="${W - M.l - M.r}" height="${H}" fill="transparent"/></svg><div class="tip"></div>`;
  const svg = el.querySelector("svg"), tip = el.querySelector(".tip"), xh = el.querySelector(".xh"), dots = el.querySelector(".dots");
  const valueAt = (s, x) => {
    const pts = s.pts; if (!pts.length) return null;
    if (s.kind === "step") { let k = -1; for (let i = 0; i < pts.length && pts[i][0] <= x; i++) k = i; return k < 0 ? null : pts[k]; }
    let lo = 0, hi = pts.length - 1;
    while (lo < hi) { const m = (lo + hi) >> 1; if (pts[m][0] < x) lo = m + 1; else hi = m; }
    const c = lo > 0 && Math.abs(pts[lo - 1][0] - x) < Math.abs(pts[lo][0] - x) ? pts[lo - 1] : pts[lo];
    return s.kind === "dots" && Math.abs(X(c[0]) - X(x)) > 10 ? null : c;
  };
  const hide = () => { tip.style.display = "none"; xh.setAttribute("visibility", "hidden"); dots.innerHTML = ""; cfg.onHover && cfg.onHover(null); };
  const move = ev => {
    const r = svg.getBoundingClientRect(), px = (ev.touches ? ev.touches[0].clientX : ev.clientX) - r.left;
    const x = x0 + (px - M.l) / (W - M.l - M.r) * (x1 - x0);
    if (x < x0 || x > x1) return hide();
    const vals = cfg.series.filter(s => s.tip !== false).map(s => ({ s, p: valueAt(s, x) })).filter(v => v.p && v.p[1] != null);
    xh.setAttribute("x1", px); xh.setAttribute("x2", px); xh.setAttribute("visibility", "visible");
    dots.innerHTML = vals.map(v => `<circle cx="${X(v.p[0])}" cy="${Y(v.p[1])}" r="4.5" fill="${v.s.color}" stroke="${css("--s")}" stroke-width="2"/>`).join("");
    const html = cfg.tip ? cfg.tip(x, vals) : null;
    if (html) { tip.innerHTML = html; tip.style.display = "block"; tip.style.left = Math.min(Math.max(0, px + 12), W - tip.offsetWidth) + "px"; tip.style.top = (cfg.legend ? 26 : 4) + "px"; }
    else tip.style.display = "none";
    cfg.onHover && cfg.onHover(x);
  };
  const hit = el.querySelector(".hit");
  hit.addEventListener("mousemove", move); hit.addEventListener("mouseleave", hide);
  hit.addEventListener("touchmove", move, { passive: true }); hit.addEventListener("touchend", hide);
  if (cfg.onClick) { hit.style.cursor = "pointer"; hit.addEventListener("click", ev => { const r = svg.getBoundingClientRect(); cfg.onClick(x0 + (ev.clientX - r.left - M.l) / (W - M.l - M.r) * (x1 - x0)); }); }
}
const tipRow = (color, text) => `<div><span class="k" style="background:${color}"></span>${text}</div>`;

function sessionCharts(d, a, hl) {
  const pts = d.points, maxKm = pts[pts.length - 1][0] / 1000;
  const kmTicks = []; for (let k = 0; k <= maxKm; k += niceStep(maxKm, 8)) kmTicks.push(k);
  const x = { min: 0, max: maxKm, ticks: kmTicks, fmt: v => `${n1.format(v).replace(/[.,]0$/, "")} km` };
  const bands = hl.map(([s, e]) => [s / 1000, e / 1000]);
  const near = xk => { let lo = 0, hi = pts.length - 1; while (lo < hi) { const m = (lo + hi) >> 1; if (pts[m][0] / 1000 < xk) lo = m + 1; else hi = m; } return pts[lo]; };
  const common = q => `<div class="mu">${km(q[0])} km · ${dur(q[1])}</div>`;
  const paces = pts.map(p => p[4]).filter(v => v != null);
  const lo = Math.max(120, Math.floor((paces.slice().sort((a, b) => a - b)[Math.floor(paces.length * 0.02)] || 240) / 30) * 30);
  const hi = Math.ceil((paces.slice().sort((a, b) => a - b)[Math.floor(paces.length * 0.97)] || 480) / 30) * 30 + 30;
  chart(document.getElementById("pacechart"), {
    height: 220, x, bands, y: { min: lo, max: hi, step: hi - lo > 300 ? 60 : 30, invert: true, fmt: v => dur(v) },
    series: [{ name: "Pace", color: css("--s1"), kind: "line", pts: pts.map(p => [p[0] / 1000, p[4]]) }],
    tip: xk => { const q = near(xk); return common(q) + tipRow(css("--s1"), `<b>${q[4] ? dur(q[4]) : "stopped"}</b> /km`) + (q[6] ? tipRow(css("--s2"), `${q[6]} bpm`) : ""); },
    onHover: xk => hoverAt(d, xk == null ? null : xk * 1000),
  });
  if (document.getElementById("hrchart")) {
    const hrs = pts.map(p => p[6]).filter(v => v != null);
    chart(document.getElementById("hrchart"), {
      height: 150, x, bands, y: { min: Math.floor(Math.min(...hrs) / 10) * 10, max: Math.ceil(Math.max(...hrs) / 10) * 10 + 5 },
      series: [{ name: "HR", color: css("--s2"), kind: "line", pts: pts.map(p => [p[0] / 1000, p[6]]) }],
      tip: xk => { const q = near(xk); return common(q) + (q[6] ? tipRow(css("--s2"), `<b>${q[6]}</b> bpm`) : ""); },
      onHover: xk => hoverAt(d, xk == null ? null : xk * 1000),
    });
  }
  if (document.getElementById("elechart")) {
    const es = pts.map(p => p[5]).filter(v => v != null);
    const e0 = Math.floor(Math.min(...es) / 10) * 10, e1 = Math.max(e0 + 20, Math.ceil(Math.max(...es) / 10) * 10);
    chart(document.getElementById("elechart"), {
      height: 120, x, bands, y: { min: e0, max: e1 },
      series: [{ name: "Elevation", color: css("--s3"), kind: "area", pts: pts.map(p => [p[0] / 1000, p[5]]) }],
      tip: xk => { const q = near(xk); return common(q) + (q[5] != null ? tipRow(css("--s3"), `<b>${n0.format(q[5])}</b> m`) : ""); },
      onHover: xk => hoverAt(d, xk == null ? null : xk * 1000),
    });
  }
}

function yoyChart(el) {
  const ys = yearsOf(sportActs());
  const slot = ["--s1", "--s2", "--s3"];
  const doy = t => (t - new Date(t.getFullYear(), 0, 1)) / 864e5;
  const now = new Date();
  const series = ys.map((y, i) => {
    let c = 0;
    const pts = [[0, 0, ""]].concat(sportActs().filter(a => a.year === y).sort((a, b) => a.start.localeCompare(b.start)).map(a => { c += a.dist / 1000; return [doy(a.t), c]; }));
    pts.push([y === now.getFullYear() ? doy(now) : 365, c]);
    const recent = i < 3;
    return { name: String(y), color: recent ? css(slot[i]) : css("--older"), width: recent ? 2 : 1.5, kind: "step", pts, label: recent ? String(y) : "", recent };
  }).reverse();
  const legend = series.filter(s => s.recent).reverse().map(s => [s.name, s.color]).concat(series.some(s => !s.recent) ? [["Older years", css("--older")]] : []);
  chart(el, {
    height: 230, labels: true, legend: series.length > 1 ? legend : null, series,
    x: { min: 0, max: 365, ticks: [0, 59, 120, 181, 243, 304], fmt: dd => MON[new Date(2021, 0, 1 + dd).getMonth()] },
    tip: (dd, vals) => `<div class="mu">${new Date(2021, 0, 1 + Math.floor(dd)).toLocaleDateString(undefined, { day: "numeric", month: "short" })}</div>`
      + vals.sort((u, v) => v.p[1] - u.p[1]).map(v => tipRow(v.s.color, `${v.s.name} <b>${n0.format(v.p[1])} km</b>`)).join(""),
  });
}

function cumChart(el) {
  const list = sportActs().slice().sort((a, b) => a.start.localeCompare(b.start));
  if (!list.length) return;
  let c = 0;
  const pts = [[+list[0].t, 0, null]].concat(list.map(a => { c += a.dist / 1000; return [+a.t, c, a]; }));
  const x0 = +list[0].t, x1 = Math.max(+list[list.length - 1].t, x0 + 864e5);
  const span = (x1 - x0) / 864e5 / 365, ticks = [];
  for (let y = list[0].year; y <= list[list.length - 1].year + 1; y++)
    for (let m = 0; m < 12; m += span > 6 ? 12 : span > 2 ? 6 : 3) { const t = +new Date(y, m, 1); if (t >= x0 && t <= x1) ticks.push(t); }
  chart(el, {
    height: 230, series: [{ name: "Total", color: css("--s1"), kind: "step", pts }],
    x: { min: x0, max: x1, ticks, fmt: t => { const d = new Date(t); return d.getMonth() ? MON[d.getMonth()] : d.getFullYear(); } },
    tip: (t, vals) => vals.map(v => `<div class="mu">${v.p[2] ? `${day(v.p[2].start)} · +${distText(v.p[2].dist, SPORT)}` : ""}</div>` + tipRow(v.s.color, `<b>${n0.format(v.p[1])} km</b> in total`)).join(""),
  });
}

function monthChart(el, list) {
  if (!el) return;
  const byM = {};
  for (const a of list) { const k = a.year * 12 + a.t.getMonth(); byM[k] = (byM[k] || 0) + a.dist; }
  const keys = Object.keys(byM).map(Number);
  if (!keys.length) { el.innerHTML = `<div class="empty">–</div>`; return; }
  let last = Math.max(...keys), first = PERIOD === "all" ? Math.max(Math.min(...keys), last - 23) : PERIOD * 12;
  if (PERIOD !== "all") last = PERIOD * 12 + 11;
  const months = []; for (let k = first; k <= last; k++) months.push(k);
  const W = Math.max(280, el.clientWidth), H = 230, M = { l: 46, r: 8, t: 10, b: 24 };
  const vmax = Math.max(...months.map(k => byM[k] || 0)) / 1000, step = niceStep(vmax, 4), top = Math.ceil(vmax / step) * step || step;
  const bw = (W - M.l - M.r) / months.length, Y = v => H - M.b - v / top * (H - M.t - M.b);
  let g = "";
  for (let v = 0; v <= top + 1e-9; v += step) g += `<line x1="${M.l}" x2="${W - M.r}" y1="${Y(v)}" y2="${Y(v)}" stroke="${v ? css("--grid") : css("--axis")}"/><text x="${M.l - 6}" y="${Y(v) + 4}" text-anchor="end">${n0.format(v)}</text>`;
  months.forEach((k, i) => {
    const v = (byM[k] || 0) / 1000, x = M.l + i * bw + 1, w = Math.max(1, bw - 2), y = Y(v), h = H - M.b - y;
    if (v > 0) g += `<path d="M${x},${H - M.b}V${y + Math.min(4, h)}q0,-4 4,-4H${x + w - 4}q4,0 4,4V${H - M.b}Z" fill="${css("--s1")}"><title>${MON[k % 12]} ${Math.floor(k / 12)}: ${n1.format(v)} km</title></path>`;
    if (k % 12 === 0 || months.length <= 12 || (k % 3 === 0 && months.length <= 24)) g += `<text x="${x + w / 2}" y="${H - 6}" text-anchor="middle">${k % 12 === 0 && months.length > 12 ? Math.floor(k / 12) : MON[k % 12]}</text>`;
  });
  el.innerHTML = `<svg viewBox="0 0 ${W} ${H}" height="${H}">${g}</svg>`;
}

function progressionChart(el, k) {
  if (!el) return;
  const all = efforts(k).sort((a, b) => a.a.start.localeCompare(b.a.start));
  if (!all.length) { el.innerHTML = `<div class="empty">–</div>`; return; }
  let best = Infinity;
  const record = [];
  for (const x of all) if (x.secs < best) { best = x.secs; record.push([+x.a.t, x.secs, x]); }
  const x0 = +all[0].a.t, x1 = Math.max(+all[all.length - 1].a.t, x0 + 864e5 * 30);
  record.push([x1, best, null]);
  const secs = all.map(x => x.secs);
  const s0 = Math.min(...secs), s1 = Math.max(...secs), pad = Math.max(5, (s1 - s0) * 0.08);
  const span = (x1 - x0) / 864e5 / 365, ticks = [];
  for (let y = all[0].a.year; y <= all[all.length - 1].a.year + 1; y++)
    for (let m = 0; m < 12; m += span > 6 ? 12 : span > 2 ? 6 : 3) { const t = +new Date(y, m, 1); if (t >= x0 && t <= x1) ticks.push(t); }
  const step = niceTimeStep(s1 - s0 + 2 * pad, 4);
  chart(el, {
    height: 220, legend: [["Each " + SPORT + "'s fastest " + k, css("--s1"), true], ["Personal best at the time", css("--s2")]],
    y: { min: Math.floor((s0 - pad) / step) * step, max: Math.ceil((s1 + pad) / step) * step, step, invert: true, fmt: v => dur(v) },
    x: { min: x0, max: x1, ticks, fmt: t => { const d = new Date(t); return d.getMonth() ? MON[d.getMonth()] : d.getFullYear(); } },
    series: [{ name: "Runs", color: css("--s1"), kind: "dots", pts: all.map(x => [+x.a.t, x.secs, x]) },
             { name: "PB", color: css("--s2"), kind: "step", width: 2, pts: record, tip: false }],
    tip: (t, vals) => { const v = vals.find(v => v.s.kind === "dots"); return v ? `<div class="mu">${day(v.p[2].a.start)}</div>` + tipRow(v.s.color, `<b>${dur(v.p[1])}</b> · ${pace(v.p[1], v.p[2].e - v.p[2].s)} ${paceUnit(SPORT)}`) : null; },
    onClick: t => { const v = all.reduce((b, x) => !b || Math.abs(+x.a.t - t) < Math.abs(+b.a.t - t) ? x : b, null); if (v) location.hash = segHref(v.a.id, v.s, v.e); },
  });
}

addEventListener("resize", () => { clearTimeout(window._rz); window._rz = setTimeout(() => { if (!["heatmap", "activity"].includes(route()[0])) render(); }, 200); });
matchMedia("(prefers-color-scheme: dark)").addEventListener("change", render);
load();
if (!RO()) api("GET", "/api/update").then(u => { UPDATE = u; render(); }).catch(() => {});
