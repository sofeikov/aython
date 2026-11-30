// The recorded benchmark ratios: for every program with a row in
// bench/results/<machine>.md, ELF best time over CPython best time on a
// logarithmic axis centred on 1x (bars left of the line: the ELF was faster;
// right: CPython was). Pick a program to see what its loop makes the ELF do,
// its source, every timed round of both sides, and the helper calls one pass
// of its loop makes in the emitted assembly.
//
// The method behind the numbers is src/aython/bench.py `bench_one` (alternating
// order, best of N, ratio = best ELF / best CPython). The numbers come from
// docsite/figures/bench.py (parsing the results file) and the descriptions and
// call counts from docsite/figures/speed.py (reading bench/programs/ and the
// assembly the real codegen emits). Nothing here is typed in; if bench.py's
// report layout or the ratio's definition changes, this figure must change too.
//
// Data: data/bench.json, data/speed.json. Attributes: data-program (initially
// selected program). Keys: Tab to the sort control and the bars; Up/Down (and
// Home/End) move between programs; the detail pane is announced.

import { h, loadData, seg, fmtX, fmtS, uid } from "./util.js";

// The axis always shows at least this span, so a chart of one regime still shows 1x in context.
const MIN_LO = 0.05;
const MIN_HI = 2;
// Tick values on the log axis; the ones inside the span are drawn.
const TICKS = [0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5];

export const css = `
.bn-chart { display: grid; grid-template-columns: minmax(6.5rem, max-content) minmax(8rem, 1fr) 3.6rem; column-gap: .7rem; row-gap: .2rem; align-items: center; }
.bn-row { display: contents; }
.bn-label { font-family: var(--mono); font-size: .76rem; text-align: right; background: none; border: 0; color: var(--ink); padding: .15rem .2rem; cursor: pointer; border-radius: 4px; }
.bn-label:focus-visible { outline: 2px solid var(--accent); }
.bn-label.on { background: var(--accent-soft); }
.bn-track { position: relative; height: 1.3rem; cursor: pointer; }
.bn-grid { position: absolute; top: 0; bottom: 0; width: 1px; background: var(--rule); }
.bn-grid.one { background: var(--rule-strong); width: 2px; }
.bn-bar { position: absolute; top: .2rem; bottom: .2rem; border-radius: 3px; }
.bn-bar.fast { background: var(--accent); }
.bn-bar.slow { background: var(--py); }
.bn-val { font-size: .78rem; font-variant-numeric: tabular-nums; }
.bn-axis { position: relative; height: 1.1rem; }
.bn-tick { position: absolute; transform: translateX(-50%); font-size: .68rem; color: var(--muted); font-variant-numeric: tabular-nums; }
.bn-ends { display: flex; justify-content: space-between; font-size: .72rem; color: var(--muted); }
.bn-detail { margin-top: 1rem; padding-top: .9rem; border-top: 1px solid var(--rule); }
.bn-detail h4 { font-family: var(--mono); font-size: .9rem; margin: 0 0 .4rem; }
.bn-detail p { margin: 0 0 .5rem; font-size: .86rem; }
.bn-cols { display: grid; grid-template-columns: minmax(0, 1fr) minmax(0, 1fr); gap: 1rem; }
.bn-pre { font-family: var(--mono); font-size: .74rem; line-height: 1.5; background: var(--code-bg); border: 1px solid var(--rule); border-radius: 8px; padding: .5rem .7rem; margin: 0; overflow: auto; white-space: pre; }
.bn-sub { font-size: .7rem; font-weight: 650; text-transform: uppercase; letter-spacing: .06em; color: var(--muted); margin: .6rem 0 .3rem; }
.bn-strip { position: relative; height: 1.4rem; border-bottom: 1px solid var(--rule); margin: .2rem 0 .1rem; }
.bn-dot { position: absolute; top: .35rem; width: .55rem; height: .55rem; border-radius: 50%; transform: translateX(-50%); opacity: .8; }
.bn-dot.accent { background: var(--accent); } .bn-dot.py { background: var(--py); }
.bn-dot.best { outline: 2px solid var(--ink); outline-offset: 1px; }
.bn-strip-n { font-size: .7rem; color: var(--muted); margin-top: .3rem; }
.bn-strip-l { font-size: .72rem; color: var(--muted); display: flex; justify-content: space-between; }
.bn-calls { font-size: .78rem; color: var(--ink-soft); }
.bn-calls code { font-size: .74rem; }
.bn-unrec { display: flex; flex-wrap: wrap; gap: .3rem .5rem; margin-top: .4rem; }
.bn-unrec button { font-family: var(--mono); font-size: .74rem; padding: .15rem .45rem; border-radius: 6px; border: 1px dashed var(--rule-strong); background: transparent; color: var(--ink-soft); cursor: pointer; }
.bn-unrec button.on { background: var(--accent-soft); border-style: solid; }
@media (max-width: 40rem) {
  .bn-chart { grid-template-columns: minmax(5.5rem, max-content) minmax(5rem, 1fr) 3.2rem; column-gap: .45rem; }
  .bn-cols { grid-template-columns: minmax(0, 1fr); }
}
`;

// Every timed round of one side as dots on a shared seconds axis; the best round is ringed.
function strip(rounds, best, lo, hi, cls, label) {
  const at = (t) => (hi > lo ? ((t - lo) / (hi - lo)) * 96 + 2 : 50);
  return [
    h("div", { class: "bn-strip-n" }, label),
    h("div", { class: "bn-strip", role: "img", "aria-label": `${label} rounds: ${rounds.map((t) => t.toFixed(3)).join(", ")} seconds` },
      ...rounds.map((t, i) => h("span", {
        class: `bn-dot ${cls}${t === best && rounds.indexOf(best) === i ? " best" : ""}`,
        style: `left:${at(t)}%`, title: `${label} round ${i + 1}: ${fmtS(t)}`,
      }))),
  ];
}

export default async function mount(el) {
  const [bench, speed] = await Promise.all([loadData("bench"), loadData("speed")]);
  const machine = bench.machines[0];
  const info = Object.fromEntries(speed.programs.map((p) => [p.name, p]));
  const rows = machine.rows.slice();
  const unrecorded = bench.unrecorded.slice();
  let order = "ratio";
  let current = rows.find((r) => r.program === el.dataset.program)?.program || rows[0].program;

  const lo = Math.min(MIN_LO, ...rows.map((r) => r.ratio / 1.25));
  const hi = Math.max(MIN_HI, ...rows.map((r) => r.ratio * 1.25));
  const x = (v) => ((Math.log(v) - Math.log(lo)) / (Math.log(hi) - Math.log(lo))) * 100;
  const ticks = TICKS.filter((t) => t >= lo && t <= hi);

  const chartId = uid("bn");
  const chart = h("div", { class: "bn-chart", id: chartId, role: "list", "aria-label": `ELF time over CPython time per program, ${machine.machine}` });
  const detail = h("div", { class: "bn-detail", "aria-live": "polite" });
  const unrec = h("div", { class: "bn-unrec" });

  function select(name, focus) {
    current = name;
    for (const b of el.querySelectorAll("[data-program]")) {
      const on = b.dataset.program === name;
      b.classList.toggle("on", on);
      b.setAttribute("aria-pressed", on ? "true" : "false");
      if (on && focus) b.focus();
    }
    const p = info[name];
    const row = rows.find((r) => r.program === name);
    const parts = [h("h4", {}, name)];
    parts.push(h("p", { html: p.stresses }));
    if (p.isolates) parts.push(h("p", { class: "w-note" }, h("b", {}, "bench-design.md: "), h("span", { html: p.isolates })));
    if (p.pair) parts.push(h("p", { class: "w-note" }, "Paired with ", h("code", {}, p.pair), ": the same code at a different size."));
    const left = [h("p", { class: "bn-sub" }, "Source"), h("pre", { class: "bn-pre" }, p.source.replace(/\n$/, ""))];
    const right = [];
    if (row) {
      right.push(h("p", { class: "bn-sub" }, `Every round (best of ${machine.rounds} ringed)`));
      const all = row.elf_rounds.concat(row.py_rounds);
      const tlo = Math.min(...all), thi = Math.max(...all);
      right.push(h("div", { class: "bn-strip-l" }, h("span", {}, fmtS(tlo)), h("span", {}, fmtS(thi))));
      right.push(...strip(row.elf_rounds, row.elf_s, tlo, thi, "accent", "ELF"));
      right.push(...strip(row.py_rounds, row.py_s, tlo, thi, "py", "CPython"));
      right.push(h("p", { class: "w-note" },
        "ELF best ", h("b", {}, fmtS(row.elf_s)), ", CPython best ", h("b", {}, fmtS(row.py_s)), ", ratio ", h("b", {}, fmtX(row.ratio)), "."));
    } else {
      right.push(h("p", { class: "w-note" }, `No row for this program in ${machine.file}: it has not been timed on this machine.`));
    }
    if (p.calls_per_pass !== null) {
      right.push(h("p", { class: "bn-sub" }, "Helper calls per pass of the loop, in the current codegen"));
      right.push(h("p", { class: "bn-calls" }, h("b", {}, String(p.calls_per_pass)), ": ",
        ...Object.entries(p.calls).flatMap(([fn, n], i) => [i ? ", " : "", h("code", {}, fn), ` ×${n}`])));
    }
    parts.push(h("div", { class: "bn-cols" }, h("div", {}, ...left), h("div", {}, ...right)));
    detail.replaceChildren(...parts);
  }

  function render() {
    const sorted = rows.slice().sort(order === "ratio" ? (a, b) => a.ratio - b.ratio : (a, b) => a.program.localeCompare(b.program));
    const grid = () => ticks.map((t) => h("span", { class: `bn-grid${t === 1 ? " one" : ""}`, style: `left:${x(t)}%` }));
    chart.replaceChildren(
      ...sorted.map((r) => {
        const fast = r.ratio < 1;
        const a = x(Math.min(1, r.ratio)), b = x(Math.max(1, r.ratio));
        const tip = `${r.program}: ${fmtX(r.ratio)} (${fast ? "ELF faster" : "CPython faster"})`;
        return h("div", { class: "bn-row", role: "listitem" },
          h("button", { type: "button", class: "bn-label", "data-program": r.program, title: tip, onclick: () => select(r.program, false) }, r.program.replace(/\.py$/, "")),
          h("div", { class: "bn-track", title: tip, onclick: () => select(r.program, false) }, ...grid(),
            h("span", { class: `bn-bar ${fast ? "fast" : "slow"}`, style: `left:${a}%;width:${Math.max(b - a, 0.6)}%` })),
          h("span", { class: "bn-val" }, fmtX(r.ratio)));
      }),
      h("div", { class: "bn-row", "aria-hidden": "true" }, h("span"),
        h("div", { class: "bn-axis" }, ...ticks.map((t) => h("span", { class: "bn-tick", style: `left:${x(t)}%` }, `${t}x`))), h("span")),
      h("div", { class: "bn-row", "aria-hidden": "true" }, h("span"),
        h("div", { class: "bn-ends" }, h("span", {}, "← ELF faster"), h("span", {}, "CPython faster →")), h("span")),
    );
    unrec.replaceChildren(...unrecorded.map((name) => h("button", {
      type: "button", "data-program": name, title: `${name}: not timed on this machine`, onclick: () => select(name, false),
    }, name.replace(/\.py$/, ""))));
    select(current, false);
  }

  // Up/Down/Home/End move through every program button, recorded first.
  el.addEventListener("keydown", (event) => {
    const keys = { ArrowDown: 1, ArrowUp: -1, Home: -Infinity, End: Infinity };
    if (!(event.key in keys) || !event.target.matches("[data-program]")) return;
    event.preventDefault();
    const buttons = [...el.querySelectorAll("button[data-program]")];
    const at = buttons.findIndex((b) => b.dataset.program === current);
    const step = keys[event.key];
    const next = step === -Infinity ? 0 : step === Infinity ? buttons.length - 1 : Math.min(buttons.length - 1, Math.max(0, at + step));
    select(buttons[next].dataset.program, true);
  });

  el.append(
    h("div", { class: "w-controls" },
      h("span", { class: "w-label" }, "Sort"),
      seg([{ value: "ratio", label: "by ratio" }, { value: "name", label: "by name" }], order, (v) => { order = v; render(); }),
      h("span", { class: "w-spacer" }),
      h("span", { class: "w-legend" }, h("span", {}, h("i", { class: "accent" }), "ELF faster"), h("span", {}, h("i", { class: "py" }), "CPython faster"))),
    h("div", { class: "w-stage" }, chart),
    h("p", { class: "w-note" }, `${machine.machine}: best of ${machine.rounds} alternating rounds, wall-clock seconds, from ${machine.file}. Not timed there:`),
    unrec,
    detail,
  );
  render();
}
