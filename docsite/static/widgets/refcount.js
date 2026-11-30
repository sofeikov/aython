// Reference counts, step by step: a real corpus program's generated main_main,
// with every object's count after each helper call and each store into a
// variable's slot, the free lists, and the bytes bumped from the arena.
//
// Where the rules come from: nothing is simulated here. At build time
// docsite/figures/objects.py runs the real frontend and codegen over the
// program, replays the emitted main_main against a model of runtime.s
// (aython_incref / aython_decref and the immortal SENTINEL, int_new and its
// small_ints cache, alloc_raw's bump pointer, the per-size free lists that
// decref pushes and the *_new helpers pop, list_new / list_append, obj_len,
// obj_getitem, int_add / int_sub / int_mul / int_floordiv / int_mod, the
// printers), and checks that the replayed output equals what CPython prints
// for the program. When the generated code or those helpers change, the build
// replays the new code, and stops if the replay leaves its model or disagrees
// with CPython. This file only draws.
//
// Data: data/objects.json, `refcount[]`: {key, title, program, python: [html],
// lines: [[number, html]], steps: [{lines: [numbers], note, changed: [ids],
// names: {name: id}, objs: [{id, label, kind, rc, where, freed, reused}],
// pools: {pool: [addresses, head first]}, used, stdout}]}.
// Attributes: data-program="alias" | "leakflat" picks the program shown first.
// Keyboard: Previous / Next buttons; left and right arrows while focus is in
// the figure; Home and End; the program picker (a <select>) and the slider are
// native controls.

import { h, button, loadData, range, uid } from "./util.js";

export const css = `
.rc-body { display: grid; gap: 1rem; grid-template-columns: minmax(0, 1fr); }
@media (min-width: 52rem) { .rc-body { grid-template-columns: minmax(0, 1.2fr) minmax(0, 1fr); } }
.rc-left { display: grid; gap: .6rem; min-width: 0; align-content: start; }
.rc-py { max-height: 11rem; padding: .3rem 0; }
.rc-asm { max-height: 22rem; padding: .3rem 0; }
.rc-num { display: inline-block; min-width: 2.4rem; color: var(--muted); user-select: none; }
.rc-side { display: grid; gap: .8rem; align-content: start; min-width: 0; }
.rc-side h4 { margin: 0 0 .35rem; font-size: .72rem; font-weight: 650; letter-spacing: .06em; text-transform: uppercase; color: var(--muted); }
.rc-names { display: flex; flex-wrap: wrap; gap: .3rem .5rem; font-family: var(--mono); font-size: .78rem; }
.rc-name { padding: .15rem .45rem; border: 1px solid var(--rule-strong); border-radius: 5px; background: var(--panel); }
.rc-name b { color: var(--accent); }
.rc-name.dead { color: var(--muted); text-decoration: line-through; }
.rc-objs { display: flex; flex-direction: column; gap: 3px; }
.rc-obj { display: grid; grid-template-columns: 2.2rem minmax(0, 1fr) auto; gap: .5rem; align-items: center; padding: .3rem .5rem; border-radius: 6px; background: var(--panel); border-left: 3px solid var(--rule-strong); font-size: .78rem; }
.rc-obj.live { border-left-color: var(--accent); }
.rc-obj.immortal { border-left-color: var(--alt); }
.rc-obj.freed { opacity: .5; }
.rc-obj.changed { background: var(--accent-soft); }
.rc-id { font-family: var(--mono); font-weight: 700; }
.rc-lab { min-width: 0; overflow-wrap: anywhere; }
.rc-lab i { display: block; font-style: normal; color: var(--muted); font-family: var(--mono); font-size: .68rem; }
.rc-cnt { font-family: var(--mono); font-weight: 720; font-size: 1rem; font-variant-numeric: tabular-nums; text-align: right; }
.rc-obj.immortal .rc-cnt { font-size: .7rem; font-weight: 600; color: var(--alt); }
.rc-obj.freed .rc-cnt { font-size: .7rem; font-weight: 600; color: var(--muted); }
.rc-pools { font-family: var(--mono); font-size: .74rem; color: var(--ink-soft); }
.rc-out { font-family: var(--mono); font-size: .76rem; background: var(--code-bg); border: 1px solid var(--rule); border-radius: 6px; padding: .35rem .6rem; white-space: pre-wrap; min-height: 1.6rem; margin: 0; }
.rc-pos { font-variant-numeric: tabular-nums; color: var(--muted); font-size: .84rem; }
`;

function codeLine(number, html, cls) {
  return h("span", { class: `w-code-line ${cls || ""}`.trim() }, h("span", { class: "rc-num" }, String(number)), h("span", { html }));
}

// The Python line each generated line belongs to: codegen heads every
// statement's code with a comment "# line N: ...".
function pythonLines(lines) {
  let current = null;
  const map = new Map();
  const probe = document.createElement("span");
  for (const [number, html] of lines) {
    probe.innerHTML = html;
    const match = /^#\s*line (\d+):/.exec(probe.textContent.trim());
    if (match) current = Number(match[1]);
    map.set(number, current);
  }
  return map;
}

export default async function mount(el) {
  const { refcount } = await loadData("objects");
  let trace = refcount.find((t) => t.key === el.dataset.program) || refcount[0];
  let index = 0;
  let asmNodes = new Map();
  let pyNodes = [];
  let pyOf = new Map();

  const py = h("div", { class: "w-code code rc-py", "data-lang": "python", tabindex: "0", "aria-label": "Python source" });
  const asm = h("div", { class: "w-code code rc-asm", "data-lang": "gas", tabindex: "0", "aria-label": "Generated main_main" });
  const names = h("div", { class: "rc-names" });
  const objs = h("div", { class: "rc-objs", role: "list" });
  const pools = h("div", { class: "rc-pools" });
  const out = h("pre", { class: "rc-out", "aria-label": "Output so far" });
  const note = h("p", { class: "w-note", "aria-live": "polite" });
  const pos = h("span", { class: "rc-pos" });
  const prev = button("Previous", () => go(index - 1));
  const next = button("Next", () => go(index + 1), "primary");
  let slider = null;

  function build() {
    pyNodes = trace.python.map((html, i) => codeLine(i + 1, html));
    py.replaceChildren(...pyNodes);
    asmNodes = new Map(trace.lines.map(([n, html]) => [n, codeLine(n, html)]));
    asm.replaceChildren(...asmNodes.values());
    pyOf = pythonLines(trace.lines);
    const control = range({ label: "Step", min: 1, max: trace.steps.length, value: 1, onInput: (v) => go(v - 1) });
    if (slider) slider.replaceWith(control);
    slider = control;
  }

  function scrollTo(box, node) {
    if (!node) return;
    const top = node.offsetTop - box.offsetTop;
    if (top < box.scrollTop || top > box.scrollTop + box.clientHeight - node.offsetHeight) {
      box.scrollTop = Math.max(0, top - box.clientHeight / 3);
    }
  }

  function go(i) {
    index = Math.max(0, Math.min(trace.steps.length - 1, i));
    const step = trace.steps[index];
    asmNodes.forEach((node) => node.classList.remove("on"));
    step.lines.forEach((n) => asmNodes.get(n) && asmNodes.get(n).classList.add("on"));
    scrollTo(asm, asmNodes.get(step.lines[step.lines.length - 1]));
    const line = pyOf.get(step.lines[step.lines.length - 1]);
    pyNodes.forEach((node, k) => node.classList.toggle("on", k + 1 === line));
    if (line) scrollTo(py, pyNodes[line - 1]);
    const byId = new Map(step.objs.map((o) => [o.id, o]));
    names.replaceChildren(...Object.entries(step.names).map(([name, id]) => {
      const o = byId.get(id);
      return h("span", { class: `rc-name${o && o.freed ? " dead" : ""}` }, `${name} → `, h("b", {}, `#${id}`));
    }));
    const changed = new Set(step.changed);
    objs.replaceChildren(...step.objs.map((o) => {
      const state = o.freed ? "freed" : o.rc === "immortal" ? "immortal" : "live";
      const count = o.freed ? "freed" : o.rc === "immortal" ? "immortal" : String(o.rc);
      const where = o.reused ? `${o.where} · reused #${o.reused}'s header` : o.where;
      return h("div", { class: `rc-obj ${state}${changed.has(o.id) && index > 0 ? " changed" : ""}`, role: "listitem",
        "aria-label": `#${o.id} ${o.label}: ${count}` },
        h("span", { class: "rc-id" }, `#${o.id}`),
        h("span", { class: "rc-lab" }, o.label, h("i", {}, where)),
        h("span", { class: "rc-cnt" }, count));
    }));
    const lists = Object.entries(step.pools);
    pools.replaceChildren(...(lists.length ? lists.map(([pool, heads]) => h("div", {}, `${pool}: ${heads.join(" → ")}`))
      : [h("div", {}, "all empty")]), h("div", {}, `arena bytes bumped: ${step.used}`));
    out.textContent = step.stdout;
    note.innerHTML = step.note;
    pos.textContent = `Step ${index + 1} of ${trace.steps.length}`;
    prev.disabled = index === 0;
    next.disabled = index === trace.steps.length - 1;
    slider.set(index + 1);
  }

  const pickerId = uid("rc");
  const picker = h("select", { class: "w-select", id: pickerId },
    refcount.map((t) => h("option", { value: t.key }, `${t.title} (${t.program.split("/").pop()})`)));
  picker.value = trace.key;
  picker.addEventListener("change", () => {
    trace = refcount.find((t) => t.key === picker.value);
    build();
    go(0);
  });

  el.addEventListener("keydown", (event) => {
    const moves = { ArrowLeft: index - 1, ArrowRight: index + 1, Home: 0, End: trace.steps.length - 1 };
    if (!(event.key in moves) || event.target.closest("input, select, textarea")) return;
    event.preventDefault();
    go(moves[event.key]);
  });

  build();
  el.append(
    h("div", { class: "w-controls" }, h("label", { class: "w-label", for: pickerId }, "Program"), picker),
    h("div", { class: "w-controls" }, prev, next, pos, slider),
    h("div", { class: "rc-body" },
      h("div", { class: "rc-left" }, py, asm),
      h("div", { class: "rc-side" },
        h("div", {}, h("h4", {}, "Names"), names),
        h("div", {}, h("h4", {}, "Objects and their counts"), objs),
        h("div", {}, h("h4", {}, "Free lists (head first)"), pools),
        h("div", {}, h("h4", {}, "Printed so far"), out))),
    note,
  );
  go(0);
}
