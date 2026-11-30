// Refusals: every `reject` program in the judge's corpus, with the exact message
// the real frontend refuses it with.
//
// Pick a category, then a program. The figure shows the program, the corpus
// marker the judge holds it to (`# mvp: reject:<substring>`, which the message
// must contain), the message itself with that substring marked, which stage of
// `compile_source` refused it (parsing, import flattening or checking), and the
// function and line in src/aython/frontend.py that raised it.
//
// Data: data/subset.json, written by docsite/figures/subset.py, which runs
// src/aython/frontend.py's `parse_source`, `_expand_imports` and
// `check_program` one by one over each tests/mvp/ file whose marker is
// `reject` (the judge's own `parse_expectation`), checks the message equals what
// `compile_source` raises, and finds the raising frame in the traceback. Nothing
// here is computed in the browser; when the frontend's messages, stages or the
// data's shape change, this file changes with them.
//
// Attributes: data-repo, the repository's GitHub URL, for the frontend.py line link.
//
// Keyboard: the category buttons and the program <select> are native controls;
// Previous/Next buttons step through the programs in the chosen category, and
// Left/Right arrows do the same while focus is inside the figure (not in the select).

import { h, loadData, button, seg, uid } from "./util.js";

export const css = `
.rf-wrap { container-type: inline-size; }
.rf-grid { display: grid; gap: .9rem; grid-template-columns: minmax(0, 1fr); }
@container (min-width: 46rem) { .rf-grid { grid-template-columns: minmax(0, 1.1fr) minmax(0, 1fr); } }
.rf-grid > * { min-width: 0; }
.rf-src { position: relative; overflow: auto; max-height: 22rem; margin: 0; background: var(--code-bg); border: 1px solid var(--rule);
  border-radius: 10px; padding: .45rem 0; font-family: var(--mono); font-size: .76rem; line-height: 1.5; }
.rf-l { display: flex; white-space: pre; padding-right: .7rem; }
.rf-n { flex: none; width: 2.4rem; padding-right: .7rem; text-align: right; color: var(--muted); user-select: none; }
.rf-msg { font-family: var(--mono); font-size: .8rem; line-height: 1.5; padding: .6rem .75rem; border-radius: 8px;
  background: var(--bad-soft); color: var(--ink); overflow-wrap: anywhere; }
.rf-msg mark { background: transparent; color: var(--bad); font-weight: 700; text-decoration: underline; text-underline-offset: 3px; }
.rf-facts { display: grid; grid-template-columns: max-content minmax(0, 1fr); gap: .35rem .9rem; margin: .8rem 0 0; font-size: .84rem; }
.w .rf-facts dt { margin: 0; color: var(--muted); font-weight: 400; }
.w .rf-facts dd { margin: 0; padding: 0; border: 0; overflow-wrap: anywhere; }
.rf-facts code { font-size: .8rem; white-space: normal; overflow-wrap: anywhere; }
.rf-head { font-size: .74rem; font-weight: 650; letter-spacing: .06em; text-transform: uppercase; color: var(--muted); margin: 0 0 .4rem; }
.rf-cats { flex-wrap: wrap; }
.rf-cats .w-seg { flex-wrap: wrap; }
.rf-row { display: flex; flex-wrap: wrap; gap: .5rem; align-items: center; }
.rf-row .w-select { flex: 1 1 14rem; min-width: 0; }
`;

const ALL = "__all__";

function marked(message, wanted) {
  // The message as nodes, with the judge's required substring marked.
  const at = wanted ? message.indexOf(wanted) : -1;
  if (at < 0) return [message];
  return [message.slice(0, at), h("mark", {}, wanted), message.slice(at + wanted.length)];
}

export default async function mount(el) {
  const data = await loadData("subset");
  const repo = el.dataset.repo || "";
  const refusals = data.refusals;
  let category = ALL, list = refusals, index = 0;

  const options = [{ value: ALL, label: `All ${refusals.length}` },
    ...data.categories.map((c) => ({ value: c, label: `${c} ${data.counts.category[c]}` }))];
  const cats = seg(options, ALL, (value) => { category = value; refilter(); });
  const selectId = uid("rf-program");
  const select = h("select", { class: "w-select", id: selectId });
  const prev = button("Previous", () => go(index - 1));
  const next = button("Next", () => go(index + 1));
  const src = h("div", { class: "rf-src", tabindex: "0", "aria-label": "Program source" });
  const srcHead = h("p", { class: "rf-head" });
  const msg = h("div", { class: "rf-msg", "aria-live": "polite" });
  const facts = h("dl", { class: "rf-facts" });

  el.append(
    h("div", { class: "w-controls rf-cats" }, h("span", { class: "w-label" }, "Category"), cats),
    h("div", { class: "w-controls rf-row" }, h("label", { class: "w-label", for: selectId }, "Program"), select, prev, next),
    h("div", { class: "rf-wrap" }, h("div", { class: "rf-grid" },
      h("div", {}, srcHead, src),
      h("div", {}, h("p", { class: "rf-head" }, "The frontend says"), msg, facts))));

  function refilter() {
    list = category === ALL ? refusals : refusals.filter((r) => r.category === category);
    select.replaceChildren(...list.map((r, i) => h("option", { value: i }, r.name)));
    go(0);
  }

  function go(i) {
    if (!list.length) return;
    index = Math.max(0, Math.min(list.length - 1, i));
    select.value = String(index);
    prev.disabled = index === 0;
    next.disabled = index === list.length - 1;
    const r = list[index];
    srcHead.textContent = r.path;
    src.replaceChildren(...r.source.map((html, n) =>
      h("div", { class: "rf-l" }, h("span", { class: "rf-n" }, String(n + 1)), h("span", { html: html || " " }))));
    msg.replaceChildren(...marked(r.message, r.wanted));
    const link = repo ? `${repo}/blob/main/src/aython/frontend.py#L${r.line}` : null;
    facts.replaceChildren(
      h("dt", {}, "Judge expects"), h("dd", {}, h("code", {}, `# mvp: reject:${r.wanted}`)),
      h("dt", {}, "Refused while"), h("dd", {}, data.stages[r.stage]),
      h("dt", {}, "Raised by"), h("dd", {}, h("code", {}, r.function), " at ",
        link ? h("a", { href: link }, `frontend.py:${r.line}`) : `frontend.py:${r.line}`),
      h("dt", {}, "Category"), h("dd", {}, r.category),
      h("dt", {}, "Assembled"), h("dd", {}, "nothing: the refusal is raised before codegen runs"));
  }

  select.addEventListener("change", () => go(Number(select.value)));
  el.addEventListener("keydown", (event) => {
    if (event.target === select) return;
    if (event.key === "ArrowLeft") { event.preventDefault(); go(index - 1); }
    if (event.key === "ArrowRight") { event.preventDefault(); go(index + 1); }
  });
  refilter();
}
