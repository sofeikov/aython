// A filter for the decision log on the "Decisions, and why" page: show the
// decisions of one area, or all of them, and open or fold every card at once.
//
// Rules: none of its own. The decisions are the page's static cards
// (<details class="dc-card">, grouped in <section class="dc-sec" data-area="...">),
// written from docs/core-design.md, docs/bench-design.md, docs/parser-design.md
// and AGENTS.md; this module only hides and shows them, so the page reads the
// same without JavaScript. Its stylesheet below also styles those cards. When the
// page's card markup changes, this file changes with it.
//
// Data: none. Attributes: none.
// Keyboard: the area switch and the two buttons are native buttons (Tab, Enter,
// Space). The count of shown decisions is announced through aria-live.

import { h, seg, button } from "./util.js";

export const css = `
.dc-card { border: 1px solid var(--rule); border-radius: 10px; background: var(--bg-raised); margin: .7rem 0; padding: 0 1rem; }
.dc-card[open] { padding-bottom: .4rem; border-color: var(--rule-strong); }
.dc-card > summary { cursor: pointer; padding: .75rem 0; font-family: var(--sans); font-weight: 650; font-size: 1rem; line-height: 1.4; }
.dc-card > summary::marker { color: var(--muted); }
.dc-card > summary .dc-tag { display: inline-block; margin-left: .5rem; font-size: .68rem; font-weight: 650; letter-spacing: .06em; text-transform: uppercase; color: var(--muted); vertical-align: 1px; }
.dc-card > p, .dc-card > ul { font-size: .96rem; }
.dc-card > p:first-of-type { margin-top: .2rem; }
.dc-sec[hidden] { display: none; }
.dc-count { color: var(--muted); font-size: .84rem; }
`;

export default function mount(el) {
  const sections = [...document.querySelectorAll(".dc-sec")];
  if (!sections.length) throw new Error("decisions: the page has no .dc-sec sections");
  const cards = () => [...document.querySelectorAll(".dc-card")];
  const count = h("span", { class: "dc-count", "aria-live": "polite" });
  const areas = [{ value: "all", label: "All" }, ...sections.map((sec) => ({ value: sec.dataset.area, label: sec.dataset.label || sec.dataset.area }))];

  function show(area) {
    for (const sec of sections) sec.hidden = area !== "all" && sec.dataset.area !== area;
    const shown = sections.filter((sec) => !sec.hidden).reduce((n, sec) => n + sec.querySelectorAll(".dc-card").length, 0);
    count.textContent = `${shown} decision${shown === 1 ? "" : "s"} shown`;
  }

  el.append(h("div", { class: "w-controls" },
    h("span", { class: "w-label" }, "Area"), seg(areas, "all", show),
    h("span", { class: "w-spacer" }),
    button("Open all", () => cards().forEach((card) => { card.open = true; })),
    button("Fold all", () => cards().forEach((card) => { card.open = false; }))),
  count);
  show("all");
}
