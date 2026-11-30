// The stdlib census over the recorded slices: how many files of CPython's own
// standard library the frontend accepts outright, after each slice that changed
// the subset, with the CI floor beside it.
//
// Rules come from the repository: a file counts as accepted when
// src/aython/stdlib.py census_file gets no FrontendError from
// src/aython/frontend.py compile_source; `aython stdlib-census --min-accepted N`
// (src/aython/cli.py stdlib_census) fails below the floor CI passes in
// .github/workflows/ci.yml. The numbers are the log in docs/stdlib-census.md,
// parsed at build time by docsite/figures/census.py; the census itself is not
// rerun by the build. When that log's format or census.py's keys change, this
// file changes with them.
//
// Data: data/census.json, {"baseline": {"label", "accepted", "total", "percent"},
//   "entries": [{"date", "title", "delta", "floor_from", "floor", "accepted",
//   "total", "percent"}], "latest", "ci_floor", "total_files"}.
// Keyboard: the view switch is buttons; Tab reaches the chart, where the left and
// right arrow keys move between slices and Home/End jump to the ends. The chosen
// slice is described below the chart (announced through aria-live).

import { h, s, seg, loadData, scale } from "./util.js";

// Drawing area, in viewBox units.
const W = 680, H = 300, LEFT = 44, RIGHT = 16, TOP = 26, BOTTOM = 34;
const DOT = 5;
// Headroom above and below the data, in files.
const PAD_FILES = 2;

export const css = `
.cs-chart { min-width: 21rem; }
.cs-line { fill: none; stroke: var(--accent); stroke-width: 2.2; stroke-linejoin: round; }
.cs-floor { fill: none; stroke: var(--muted); stroke-width: 1.4; stroke-dasharray: 4 4; }
.cs-dot { stroke: var(--accent); stroke-width: 1.8; cursor: pointer; outline: none; }
.cs-dot.held { fill: var(--bg-raised); }
.cs-dot.moved { fill: var(--accent); }
.cs-dot.base { fill: var(--alt); stroke: var(--alt); }
.cs-dot.on { stroke: var(--ink); stroke-width: 3; }
.cs-dot:focus-visible { stroke: var(--ink); stroke-width: 3; }
.cs-axis text { font-size: 11px; fill: var(--muted); font-variant-numeric: tabular-nums; }
.cs-axis line { stroke: var(--rule); }
.cs-gain { font-size: 11px; font-weight: 650; fill: var(--accent) !important; }
.cs-read { margin-top: .9rem; padding: .6rem .8rem; border-radius: 8px; background: var(--panel); font-size: .88rem; min-height: 4.2rem; }
.cs-read b { display: block; margin-bottom: .15rem; }
.cs-read .cs-meta { color: var(--muted); font-size: .8rem; }
`;

// Turns `code` spans of a log title into <code> elements, the rest into text.
function titleNodes(title) {
  return title.split("`").map((part, i) => (i % 2 ? h("code", {}, part) : part));
}

// Integer ticks from lo to hi, at most about six of them.
function ticks(lo, hi) {
  const step = Math.max(1, Math.ceil((hi - lo) / 6));
  const out = [];
  for (let t = Math.ceil(lo / step) * step; t <= hi; t += step) out.push(t);
  return out;
}

// The points of the chart: the baseline, then one per log entry, oldest first.
// "before" is the floor in force before the entry, from the entry before it: the
// log's early headings say only "floor 22", with no "from".
export function points(data) {
  const base = { kind: "base", title: data.baseline.label, date: null, delta: 0, accepted: data.baseline.accepted,
    total: data.baseline.total, percent: data.baseline.percent, floor: null, before: null };
  let before = null;
  return [base, ...data.entries.map((e) => {
    const p = { kind: e.delta > 0 ? "moved" : "held", ...e, before: e.floor_from ?? before };
    before = e.floor;
    return p;
  })];
}

// What happened to the CI floor at a point, in words.
export function floorText(p) {
  if (p.kind === "base") return "";
  if (p.before === null) return `CI floor set at ${p.floor}`;
  if (p.before === p.floor) return `CI floor holds at ${p.floor}`;
  return `CI floor ${p.before} → ${p.floor}`;
}

export default async function mount(el) {
  const data = await loadData("census");
  const all = points(data);
  let onlyMoved = false;
  let chosen = all.length - 1;
  const stage = h("div", { class: "w-stage" });
  const read = h("div", { class: "cs-read", "aria-live": "polite" });
  const view = seg([{ value: "all", label: "Every slice" }, { value: "moved", label: "Only slices that moved it" }], "all",
    (v) => { onlyMoved = v === "moved"; chosen = Math.min(chosen, shown().length - 1); draw(); });
  el.append(h("div", { class: "w-controls" }, h("span", { class: "w-label" }, "Show"), view), stage, read,
    h("div", { class: "w-legend" },
      h("span", {}, h("i", { class: "alt" }), "baseline"),
      h("span", {}, h("i", { class: "accent" }), "slice that raised the count"),
      h("span", {}, h("i", { style: "background:transparent;border:2px solid var(--accent)" }), "slice that held it"),
      h("span", {}, h("i", { style: "background:transparent;border-top:2px dashed var(--muted);border-radius:0;height:0" }), "CI floor after the slice")));

  function shown() {
    return onlyMoved ? all.filter((p) => p.kind !== "held") : all;
  }

  function describe(p, i, n) {
    const head = p.kind === "base" ? `Baseline: ${p.title}` : null;
    const delta = p.kind === "base" ? "" : p.delta > 0 ? `+${p.delta} file${p.delta === 1 ? "" : "s"}` : "no change in the count";
    const floor = floorText(p);
    read.replaceChildren(
      h("b", {}, head ? head : titleNodes(p.title)),
      h("span", {}, `${p.accepted} of ${p.total} files accepted (${p.percent}%)`, delta ? ` · ${delta}` : ""),
      h("br"),
      h("span", { class: "cs-meta" }, [p.date ? `Logged ${p.date}` : "The first measurement", floor ? ` · ${floor}` : "", ` · point ${i + 1} of ${n}`].join("")));
  }

  function draw() {
    const pts = shown();
    const values = pts.map((p) => p.accepted);
    const lo = Math.max(0, Math.min(...values) - PAD_FILES), hi = Math.max(...values, data.ci_floor) + PAD_FILES;
    const x = pts.length > 1 ? scale([0, pts.length - 1], [LEFT + DOT * 2, W - RIGHT - DOT * 2]) : () => (LEFT + W - RIGHT) / 2;
    const y = scale([lo, hi], [H - BOTTOM, TOP]);
    const svg = s("svg", { class: "cs-chart", viewBox: `0 0 ${W} ${H}`, role: "group",
      "aria-label": `Files accepted after each recorded slice, ${pts.length} points` });
    const axis = s("g", { class: "cs-axis" });
    for (const t of ticks(lo, hi)) {
      axis.append(s("line", { x1: LEFT, x2: W - RIGHT, y1: y(t), y2: y(t) }),
        s("text", { x: LEFT - 7, y: y(t) + 4, "text-anchor": "end" }, String(t)));
    }
    axis.append(s("text", { x: LEFT, y: TOP - 10, "text-anchor": "start" }, `stdlib files accepted (of ${data.total_files})`),
      s("text", { x: (LEFT + W - RIGHT) / 2, y: H - 8, "text-anchor": "middle" }, "recorded slices, oldest first"));
    svg.append(axis);
    // The floor applies from a slice onwards; the baseline had none.
    const floorPts = pts.map((p, i) => [i, p.floor]).filter(([, f]) => f !== null);
    if (floorPts.length) {
      const d = floorPts.map(([i, f], n) => `${n ? "L" : "M"}${x(i).toFixed(1)} ${y(f).toFixed(1)}`).join(" ");
      svg.append(s("path", { class: "cs-floor", d }));
    }
    svg.append(s("path", { class: "cs-line", d: pts.map((p, i) => `${i ? "L" : "M"}${x(i).toFixed(1)} ${y(p.accepted).toFixed(1)}`).join(" ") }));
    const dots = pts.map((p, i) => {
      const dot = s("circle", {
        class: `cs-dot ${p.kind}${i === chosen ? " on" : ""}`, cx: x(i), cy: y(p.accepted), r: DOT,
        tabindex: i === chosen ? "0" : "-1", role: "button",
        "aria-label": `${p.kind === "base" ? "Baseline" : p.title.replaceAll("`", "")}: ${p.accepted} of ${p.total}`,
        onclick: () => choose(i, true), onfocus: () => choose(i, false), onmouseenter: () => choose(i, false),
        onkeydown: (event) => {
          const step = { ArrowRight: 1, ArrowUp: 1, ArrowLeft: -1, ArrowDown: -1 }[event.key];
          if (step) { event.preventDefault(); choose(Math.max(0, Math.min(pts.length - 1, i + step)), true); }
          else if (event.key === "Home") { event.preventDefault(); choose(0, true); }
          else if (event.key === "End") { event.preventDefault(); choose(pts.length - 1, true); }
        },
      }, s("title", {}, `${p.kind === "base" ? "Baseline" : p.title.replaceAll("`", "")}: ${p.accepted}/${p.total}`));
      return dot;
    });
    // Gains are labelled on the chart; every point is labelled in the readout.
    pts.forEach((p, i) => {
      if (p.kind === "moved") svg.append(s("text", { class: "cs-gain", x: x(i), y: y(p.accepted) - 10, "text-anchor": "middle" }, `+${p.delta}`));
    });
    svg.append(...dots);
    stage.replaceChildren(svg);

    function choose(i, focus) {
      dots.forEach((dot, n) => { dot.classList.toggle("on", n === i); dot.setAttribute("tabindex", n === i ? "0" : "-1"); });
      chosen = i;
      if (focus) dots[i].focus();
      describe(pts[i], i, pts.length);
    }
    describe(pts[chosen], chosen, pts.length);
  }

  draw();
}
