// Call frames, step by step: a real call sequence from the generated assembly,
// with the registers and the stack after every step.
//
// What it shows: the instructions that build and tear down frames (push rbp,
// mov rbp rsp, the one `sub rsp` that reserves a whole frame, the pad before an
// odd number of stack arguments, argument pushes, call, ret, mov rsp rbp, pop
// rbp) one at a time, and runs of plain moves and runtime-helper calls as one
// step each. At every call it says what rsp is modulo 16.
//
// Where the rules come from: nothing here simulates anything. The steps are
// made at build time by docsite/figures/machine.py, which replays the assembly
// that src/aython/codegen.py emits (generate, _prologue_lines, _emit_fast_call,
// _emit_function, _epilogue_lines) for tests/mvp/pass_fn_fib.py and
// tests/mvp/pass_fn_wide.py, starting in runtime.s's `main` as crt calls it,
// and names every frame slot with codegen's layout rule (Frame, _slot, _temp,
// _ret_slot). When that code changes, the build replays the new code; an
// instruction the replay does not model stops the build. This file only draws,
// so it changes when the data's shape in machine.py changes.
//
// Data: data/machine.json, `traces[]`: {key, title, program, blocks: [{title,
// lines: [[number|null, html]]}], steps: [{at: [[block, line]], label, note,
// regs: {name: text}, rows: [{addr, text, role, kind, owner, rsp, rbp}], mod,
// calls: [{target, mod, ok}]}]}.
// Attributes: data-trace="fib" | "wide" picks the trace shown first.
// Keyboard: Previous / Next buttons; left and right arrows while focus is in
// the figure; Home and End for the first and last step; the trace picker and
// the slider are native controls.

import { h, button, loadData, seg, range, stat, uid } from "./util.js";

export const css = `
.cf-body { display: grid; gap: 1rem; grid-template-columns: minmax(0, 1fr); container-type: inline-size; }
.cf-code { max-height: 17rem; padding: .3rem 0; }
.cf-block { padding: .35rem .8rem .2rem; font-family: var(--sans); font-size: .72rem; font-weight: 650; letter-spacing: .04em; color: var(--muted); border-top: 1px solid var(--rule); }
.cf-block:first-child { border-top: 0; }
.cf-num { display: inline-block; min-width: 2.6rem; color: var(--muted); user-select: none; }
.cf-skip { color: var(--muted); font-style: italic; }
.cf-side { display: grid; gap: .8rem 1.2rem; align-content: start; min-width: 0; grid-template-columns: minmax(0, 1fr); }
@container (min-width: 34rem) { .cf-side { grid-template-columns: minmax(0, 15rem) minmax(0, 1fr); } }
.cf-side h4 { margin: 0 0 .35rem; font-size: .72rem; font-weight: 650; letter-spacing: .06em; text-transform: uppercase; color: var(--muted); }
.cf-regs { display: grid; grid-template-columns: repeat(auto-fill, minmax(11rem, 1fr)); gap: 2px 1rem; font-family: var(--mono); font-size: .76rem; }
.cf-reg { display: flex; gap: .5rem; min-width: 0; padding: .1rem 0; }
.cf-reg b { color: var(--muted); font-weight: 600; min-width: 2.6rem; }
.cf-reg span { overflow-wrap: anywhere; }
.cf-reg.changed span { color: var(--accent); font-weight: 650; }
.cf-stack { display: flex; flex-direction: column; gap: 2px; font-size: .76rem; }
.cf-row { display: grid; grid-template-columns: 6.6rem minmax(0, 1fr) auto; gap: .5rem; align-items: baseline; padding: .28rem .5rem; border-radius: 5px; background: var(--panel); border-left: 3px solid var(--rule-strong); }
.cf-row.own-cur { border-left-color: var(--accent); }
.cf-row.own-up { border-left-color: var(--alt); }
.cf-row.gap { background: transparent; border: 1px dashed var(--rule-strong); border-left-width: 3px; color: var(--muted); font-style: italic; }
.cf-row.changed { background: var(--accent-soft); }
.cf-addr { font-family: var(--mono); color: var(--muted); font-size: .7rem; }
.cf-what { min-width: 0; overflow-wrap: anywhere; }
.cf-what i { display: block; font-style: normal; color: var(--muted); font-size: .7rem; }
.cf-ptr { font-family: var(--mono); font-size: .68rem; font-weight: 700; color: var(--accent); white-space: nowrap; }
.cf-legend { display: flex; flex-wrap: wrap; gap: .3rem 1rem; font-size: .74rem; color: var(--muted); }
.cf-legend span::before { content: ""; display: inline-block; width: .7rem; height: .7rem; border-radius: 2px; margin-right: .35rem; vertical-align: -1px; background: var(--rule-strong); }
.cf-legend .cur::before { background: var(--accent); }
.cf-legend .up::before { background: var(--alt); }
.cf-pos { font-variant-numeric: tabular-nums; color: var(--muted); font-size: .84rem; }
@media (max-width: 40rem) { .cf-row { grid-template-columns: minmax(0, 1fr) auto; } .cf-addr { grid-column: 1 / -1; } }
`;

function lineNode(number, html) {
  if (number === null) return h("span", { class: "w-code-line cf-skip" }, html);
  return h("span", { class: "w-code-line" }, h("span", { class: "cf-num" }, String(number)), h("span", { html }));
}

export default async function mount(el) {
  const data = await loadData("machine");
  const traces = data.traces;
  let trace = traces.find((t) => t.key === el.dataset.trace) || traces[0];
  let index = 0;
  let lineNodes = [];

  const code = h("div", { class: "w-code code cf-code", "data-lang": "gas", tabindex: "0", "aria-label": "Listing" });
  const regsBox = h("div", { class: "cf-regs" });
  const stackBox = h("div", { class: "cf-stack", role: "list", "aria-label": "Stack, highest address first" });
  const note = h("p", { class: "w-note", "aria-live": "polite" });
  const pos = h("span", { class: "cf-pos" });
  const modStat = stat("rsp mod 16 after this step");
  const callStat = stat("calls in this step: rsp mod 16");
  const sliderId = uid("cf");
  const prev = button("Previous", () => go(index - 1));
  const next = button("Next", () => go(index + 1), "primary");
  let slider = null;

  function buildListing() {
    lineNodes = trace.blocks.map((block) => block.lines.map(([n, html]) => lineNode(n, html)));
    code.replaceChildren(...trace.blocks.flatMap((block, b) => [h("div", { class: "cf-block" }, block.title), ...lineNodes[b]]));
  }

  function buildSlider() {
    const control = range({ label: "Step", min: 1, max: trace.steps.length, value: index + 1, onInput: (v) => go(v - 1) });
    control.querySelector("input").id = sliderId;
    if (slider) slider.replaceWith(control);
    slider = control;
    return control;
  }

  function drawRegs(step, before) {
    regsBox.replaceChildren(...Object.entries(step.regs).map(([name, value]) =>
      h("div", { class: `cf-reg${before && before.regs[name] !== value ? " changed" : ""}` }, h("b", {}, name), h("span", {}, value))));
  }

  function drawStack(step, before) {
    const old = new Map((before ? before.rows : []).map((r) => [r.addr + r.kind, r.text]));
    stackBox.replaceChildren(...step.rows.map((row) => {
      const own = row.owner === step.label ? "own-cur" : row.owner === "crt" ? "" : "own-up";
      const changed = before && row.kind !== "gap" && old.get(row.addr + row.kind) !== row.text;
      const marks = [row.rbp ? "← rbp" : "", row.rsp ? "← rsp" : ""].filter(Boolean).join(" ");
      return h("div", { class: `cf-row ${own}${row.kind === "gap" ? " gap" : ""}${changed ? " changed" : ""}`, role: "listitem" },
        h("span", { class: "cf-addr" }, row.addr),
        h("span", { class: "cf-what" }, row.text, row.role || row.owner ? h("i", {}, [row.role, row.owner && `${row.owner}'s frame`].filter(Boolean).join(" · ")) : null),
        h("span", { class: "cf-ptr" }, marks));
    }));
  }

  function go(i) {
    index = Math.max(0, Math.min(trace.steps.length - 1, i));
    const step = trace.steps[index];
    const before = index > 0 ? trace.steps[index - 1] : null;
    lineNodes.flat().forEach((node) => node.classList.remove("on"));
    const on = step.at.map(([b, l]) => lineNodes[b][l]).filter(Boolean);
    on.forEach((node) => node.classList.add("on"));
    if (on.length) {
      const first = on[0];
      const top = first.offsetTop - code.offsetTop;
      if (top < code.scrollTop || top > code.scrollTop + code.clientHeight - first.offsetHeight) {
        code.scrollTop = Math.max(0, top - code.clientHeight / 3);
      }
    }
    drawRegs(step, before);
    drawStack(step, before);
    note.innerHTML = `<b>${step.label}</b> · ${step.note}`;
    pos.textContent = `Step ${index + 1} of ${trace.steps.length}`;
    modStat.set(String(step.mod));
    callStat.set(step.calls.length ? step.calls.map((c) => c.mod).join(", ") : "–");
    prev.disabled = index === 0;
    next.disabled = index === trace.steps.length - 1;
    slider.set(index + 1);
  }

  const picker = seg(traces.map((t) => ({ value: t.key, label: t.key === "fib" ? "fib(10)" : "add7(1, …, 7)" })), trace.key, (key) => {
    trace = traces.find((t) => t.key === key);
    index = 0;
    buildListing();
    buildSlider();
    title.textContent = `${trace.title} — ${trace.program}`;
    go(0);
  });
  const title = h("p", { class: "w-note" }, `${trace.title} — ${trace.program}`);

  el.addEventListener("keydown", (event) => {
    const moves = { ArrowLeft: index - 1, ArrowRight: index + 1, Home: 0, End: trace.steps.length - 1 };
    if (!(event.key in moves) || event.target.closest("input, select, textarea")) return;
    event.preventDefault();
    go(moves[event.key]);
  });

  buildListing();
  el.append(
    h("div", { class: "w-controls" }, h("span", { class: "w-label" }, "Call"), picker, prev, next, pos, buildSlider()),
    title,
    h("div", { class: "cf-body" },
      code,
      h("div", { class: "cf-side" },
        h("div", {}, h("h4", {}, "Registers"), regsBox),
        h("div", {}, h("h4", {}, "Stack (high addresses first)"), stackBox,
          h("div", { class: "cf-legend" }, h("span", { class: "cur" }, "running function's frame"), h("span", { class: "up" }, "callers' frames"))))),
    note,
    h("div", { class: "w-readout" }, modStat, callStat),
  );
  go(0);
}
