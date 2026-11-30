// Object layouts, byte by byte: pick a value and see the blocks of memory that
// hold it, with each 8-byte field's offset, its contents, and where its
// pointers lead.
//
// Where the rules come from: nothing is computed here. At build time
// docsite/figures/objects.py compiles `v = <value>` with the real frontend and
// codegen, replays the emitted main_main against a model of runtime.s
// (int_new and its small_ints cache, alloc_raw's bump pointer, list_new /
// tuple_new / dict_new / set_new and their 8-slot starting buffers,
// obj_setitem's dict insert with obj_hash, set_add_entry's start bucket,
// range_new, str_new, float_new, aython_incref / aython_decref), and draws the
// object graph v points to, field by field, from the layouts in the "Object
// model" comment at the top of runtime.s (sets: docs/core-design.md). Arena
// offsets are those a fresh arena would give: the program allocates nothing
// before v. When those helpers or layouts change, objects.py and this figure
// change with them.
//
// Data: data/objects.json: `examples[]` ({title, source, asm: [html], bytes,
// blocks: [{id, title, where, kind, size, rows: [{off, field, value, note,
// to}]}]}) and `tags[]` ({name, hex}).
// Attributes: data-example="list" picks the value shown first (an example title).
// Keyboard: the value picker is a native <select>; pointer fields are buttons
// that move focus to the block they point to.

import { h, loadData, uid } from "./util.js";

export const css = `
.ly-top { display: flex; flex-wrap: wrap; gap: .6rem 1rem; align-items: center; margin-bottom: .8rem; }
.ly-src { font-family: var(--mono); font-size: .84rem; background: var(--code-bg); border: 1px solid var(--rule); border-radius: 6px; padding: .2rem .5rem; }
.ly-blocks { display: grid; gap: .8rem; grid-template-columns: repeat(auto-fill, minmax(min(100%, 21rem), 1fr)); align-items: start; }
.ly-block { border: 1px solid var(--rule-strong); border-radius: 8px; overflow: hidden; background: var(--bg-raised); scroll-margin: 4rem; }
.ly-block.buffer { border-style: dashed; }
.ly-block.static { border-color: var(--alt); }
.ly-block.hit { outline: 3px solid var(--accent); outline-offset: 1px; }
.ly-head { display: flex; justify-content: space-between; gap: .6rem; padding: .4rem .6rem; background: var(--panel); font-size: .8rem; font-weight: 650; }
.ly-head span { font-family: var(--mono); font-weight: 500; color: var(--muted); font-size: .72rem; }
.ly-block.static .ly-head span { color: var(--alt); }
.ly-rows { width: 100%; border-collapse: collapse; font-size: .74rem; }
.ly-rows td { padding: .22rem .5rem; border-top: 1px solid var(--rule); vertical-align: top; }
.ly-rows td.off { font-family: var(--mono); color: var(--muted); white-space: nowrap; width: 3.2rem; }
.ly-rows td.fld { font-family: var(--mono); white-space: nowrap; }
.ly-rows td.val { font-family: var(--mono); overflow-wrap: anywhere; }
.ly-rows td.val i { display: block; font-family: var(--sans); font-style: normal; color: var(--muted); font-size: .7rem; }
.ly-rows tr.spare td { color: var(--muted); }
.ly-go { font: inherit; color: var(--accent); background: none; border: 0; padding: 0; cursor: pointer; text-align: left; text-decoration: underline; text-underline-offset: 2px; }
.ly-asm { margin-top: .8rem; }
.ly-asm summary { cursor: pointer; font-size: .82rem; color: var(--muted); }
.ly-asm .w-code { max-height: 18rem; margin-top: .4rem; padding: .4rem 0; }
@media (max-width: 40rem) { .ly-rows td.off { width: 2.4rem; } }
`;

// Notes objects.py gives the rows of a buffer that hold nothing; runs of at
// least MIN_RUN of them are drawn as one row.
const EMPTY_NOTES = new Set(["spare capacity", "empty", "virgin", "unused (24 bytes)"]);
const MIN_RUN = 3;

export default async function mount(el) {
  const { examples, tags } = await loadData("objects");
  const tagHex = Object.fromEntries(tags.map((t) => [`&type_${t.name}`, t.hex]));
  const id = uid("ly");
  const select = h("select", { class: "w-select", id }, examples.map((ex, i) => h("option", { value: i }, ex.title)));
  const src = h("code", { class: "ly-src" });
  const total = h("span", { class: "w-note" });
  const blocks = h("div", { class: "ly-blocks" });
  const asm = h("div", { class: "w-code code", "data-lang": "gas", tabindex: "0", "aria-label": "Generated assembly" });
  const note = h("p", { class: "w-note", "aria-live": "polite" });

  function focusBlock(target) {
    const node = blocks.querySelector(`[data-block="${target}"]`);
    if (!node) return;
    blocks.querySelectorAll(".hit").forEach((n) => n.classList.remove("hit"));
    node.classList.add("hit");
    node.focus({ preventScroll: true });
    node.scrollIntoView({ block: "nearest", behavior: "smooth" });
    note.textContent = `Followed the pointer to ${node.dataset.title} at ${node.dataset.where}.`;
  }

  function row(r) {
    const value = r.to
      ? h("button", { type: "button", class: "ly-go", onclick: () => focusBlock(r.to) }, r.value)
      : h("span", {}, tagHex[r.value] ? `${r.value} (.quad ${tagHex[r.value]})` : r.value);
    return h("tr", { class: r.spare || r.value === "—" ? "spare" : "" },
      h("td", { class: "off" }, `+${r.off}`), h("td", { class: "fld" }, r.field),
      h("td", { class: "val" }, value, r.note ? h("i", {}, r.note) : null));
  }

  // Runs of at least MIN_RUN empty rows in a buffer collapse into one row.
  function collapse(rows) {
    const out = [];
    let run = [];
    const flush = () => {
      if (run.length >= MIN_RUN) {
        const first = run[0];
        const last = run[run.length - 1];
        out.push({ off: first.off, field: `${first.field} … ${last.field}`, value: first.value, note: `${first.note}: ${run.length} of them`, spare: true });
      } else out.push(...run);
      run = [];
    };
    for (const r of rows) {
      if (EMPTY_NOTES.has(r.note)) run.push(r);
      else { flush(); out.push(r); }
    }
    flush();
    return out;
  }

  function block(b) {
    const rows = b.kind === "buffer" ? collapse(b.rows) : b.rows;
    const isStatic = !b.where.startsWith("arena");
    return h("section", { class: `ly-block ${b.kind}${isStatic ? " static" : ""}`, "data-block": b.id, "data-title": b.title, "data-where": b.where, tabindex: "-1", "aria-label": `${b.title} at ${b.where}` },
      h("div", { class: "ly-head" }, b.title, h("span", {}, `${b.where} · ${b.size} B`)),
      h("table", { class: "ly-rows" }, h("tbody", {}, rows.map(row))));
  }

  function show(ex) {
    src.textContent = ex.source;
    total.textContent = ex.bytes ? `${ex.bytes} bytes of arena used` : "no arena bytes: v points into .data";
    blocks.replaceChildren(...ex.blocks.map(block));
    asm.replaceChildren(...ex.asm.map((html) => h("span", { class: "w-code-line", html: html || " " })));
    note.textContent = "";
  }

  select.addEventListener("change", () => show(examples[Number(select.value)]));
  const first = Math.max(0, examples.findIndex((ex) => ex.title === el.dataset.example));
  select.value = String(first);
  el.append(
    h("div", { class: "ly-top" }, h("label", { class: "w-label", for: id }, "Value"), select, src, total),
    blocks,
    note,
    h("details", { class: "ly-asm" }, h("summary", {}, "The generated assembly that builds it"), asm),
  );
  show(examples[first]);
}
