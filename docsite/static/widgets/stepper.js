// A generic step-through: a listing on one side, a table of named values on the
// other, and a note per step saying what happened. Each step highlights some
// lines of the listing and sets the values; values that changed since the
// previous step are marked.
//
// Rules: none of its own. The listing and the states are what the page wrote,
// usually with emit_text(...) or runtime_text(...) for the listing, so the code
// is the real code; the states are the page author's reading of it, and the
// page is responsible for keeping them true when that code changes.
//
// Configuration, written by the page helper stepper(...) (see docsite/README.md)
// as a <script type="application/json"> child:
//   {"title": "", "stateTitle": "Registers", "code": [html line, ...],
//    "steps": [{"label": html, "note": html, "lines": [1-based line numbers], "state": {name: text}}]}
//
// Keyboard: Previous / Next buttons, and the left and right arrow keys while
// focus is anywhere in the figure; Home and End jump to the first and last step.
// The note is announced through an aria-live region.

import { h, button } from "./util.js";

export const css = `
.st-title { font-weight: 700; font-size: 1rem; margin: 0 0 .8rem !important; }
.st-body { display: grid; gap: 1rem; grid-template-columns: minmax(0, 1fr); }
.st-body.has-code.has-state { grid-template-columns: minmax(0, 1.6fr) minmax(0, 1fr); }
@media (max-width: 40rem) { .st-body.has-code.has-state { grid-template-columns: minmax(0, 1fr); } }
.st-code { max-height: 24rem; padding: .5rem 0; }
.st-state { font-size: .84rem; }
.st-state h4 { margin: 0 0 .4rem; font-size: .74rem; font-weight: 650; letter-spacing: .06em; text-transform: uppercase; color: var(--muted); }
.st-state table { font-size: .82rem; }
.st-state td { padding: .3rem .6rem .3rem 0; }
.st-state td:first-child { font-family: var(--mono); color: var(--muted); white-space: nowrap; }
.st-state td:last-child { font-family: var(--mono); word-break: break-word; }
.st-state tr.changed td:last-child { color: var(--accent); font-weight: 650; }
.st-state tr.changed td:first-child::after { content: " •"; color: var(--accent); }
.st-pos { font-variant-numeric: tabular-nums; color: var(--muted); font-size: .84rem; }
.st-label { font-weight: 650; }
.st-note { margin: .9rem 0 0 !important; font-size: .92rem; line-height: 1.55; padding: .6rem .8rem; border-radius: 8px; background: var(--panel); min-height: 2.6rem; }
`;

export default function mount(el, config) {
  const steps = config.steps || [];
  if (!steps.length) throw new Error("stepper: no steps");
  const codeLines = (config.code || []).map((html) => h("span", { class: "w-code-line", html: html || " " }));
  const code = codeLines.length ? h("div", { class: "w-code code st-code", tabindex: "0", "aria-label": "Listing" }, codeLines) : null;
  const stateBox = h("div", { class: "st-state" });
  const hasState = steps.some((s) => Object.keys(s.state || {}).length);
  const note = h("p", { class: "st-note", "aria-live": "polite" });
  const label = h("span", { class: "st-label" });
  const pos = h("span", { class: "st-pos" });
  const prev = button("Previous", () => go(index - 1));
  const next = button("Next", () => go(index + 1), "primary");
  let index = 0;

  function drawState(i) {
    const now = steps[i].state || {};
    const before = i > 0 ? steps[i - 1].state || {} : {};
    const rows = Object.entries(now).map(([name, value]) =>
      h("tr", { class: i > 0 && before[name] !== value ? "changed" : "" }, h("td", {}, name), h("td", {}, value)));
    stateBox.replaceChildren(h("h4", {}, config.stateTitle || "State"),
      rows.length ? h("table", {}, h("tbody", {}, rows)) : h("p", { class: "w-note" }, "Nothing yet."));
  }

  function go(i) {
    index = Math.max(0, Math.min(steps.length - 1, i));
    const step = steps[index];
    const on = new Set(step.lines || []);
    codeLines.forEach((line, n) => line.classList.toggle("on", on.has(n + 1)));
    if (code && on.size) {
      // Scroll the listing, not the page, to the first highlighted line.
      const first = codeLines[Math.min(...on) - 1];
      const top = first.offsetTop - code.offsetTop;
      if (top < code.scrollTop || top > code.scrollTop + code.clientHeight - first.offsetHeight) {
        code.scrollTop = Math.max(0, top - code.clientHeight / 3);
      }
    }
    if (hasState) drawState(index);
    label.innerHTML = step.label;
    pos.textContent = `Step ${index + 1} of ${steps.length}`;
    note.innerHTML = step.note;
    prev.disabled = index === 0;
    next.disabled = index === steps.length - 1;
  }

  el.addEventListener("keydown", (event) => {
    const moves = { ArrowLeft: index - 1, ArrowRight: index + 1, Home: 0, End: steps.length - 1 };
    if (!(event.key in moves) || event.target.closest("input, select, textarea")) return;
    event.preventDefault();
    go(moves[event.key]);
  });

  const body = h("div", { class: `st-body${code ? " has-code" : ""}${hasState ? " has-state" : ""}` }, code, hasState ? stateBox : null);
  const parts = [
    config.title ? h("p", { class: "st-title" }, config.title) : null,
    h("div", { class: "w-controls" }, prev, next, pos, label),
    body,
    note,
  ];
  el.append(...parts.filter(Boolean));
  go(0);
}
