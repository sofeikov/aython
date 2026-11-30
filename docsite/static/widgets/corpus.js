// The judge's corpus, browsable: every program under tests/mvp/, filtered by
// its `# mvp:` kind and by a search over names and source, with the program,
// what the judge asserts about it, and the evidence from the other side.
//
// The rules shown come from src/aython/judge.py: `parse_expectation` (the
// kinds), `check_file` with `_check_pass`, `_check_error`, `_check_abort` and
// `_check_reject` (what each kind asserts). The evidence comes from
// docsite/figures/judgecorpus.py, which runs every pass/error/abort program
// under CPython at build time the way `judge.run_cpython` does, and puts every
// reject program through `frontend.compile_source`. No aython ELF is run to
// make this figure. If the judge's checks change, KIND_RULES below must change
// with them.
//
// Data: data/judgecorpus.json. Attributes: data-kind (initial filter: "all",
// "pass", "error", "abort", "reject", "skip"), data-file (initial program).
// Keys: Tab to the filter, the search box and the list; Up/Down (and Home/End)
// move through the list; the detail pane updates and is announced.

import { h, loadData, seg, uid } from "./util.js";

// What the judge asserts for each kind, as `judge.check_file` implements it.
const KIND_RULES = {
  pass: "Build the ELF, run both sides with the same argv. Pass when both exit 0 and the ELF's stdout bytes equal CPython's exactly. Stderr is not compared.",
  error: "Both sides must exit non-zero and both stderrs must contain the named kind. Stdout is not compared.",
  abort: "Only the ELF is judged: it must exit non-zero with the named kind on stderr. CPython is run by the judge but its result is ignored: this is a recorded divergence.",
  reject: "Nothing is built. The frontend must refuse the program with a message that contains aython: unsupported: and the named text.",
  skip: "A helper module other programs import. It is never built or run on its own and is reported ok-skip.",
};
const KINDS = ["all", "pass", "error", "abort", "reject", "skip"];
// Most matches the list shows at once; the rest are counted, not drawn.
const MAX_LIST = 400;

export const css = `
.cp-wrap { display: grid; grid-template-columns: minmax(12rem, 17rem) minmax(0, 1fr); gap: 1rem; }
.cp-search { font: inherit; font-size: .86rem; padding: .38rem .6rem; border-radius: 8px; border: 1px solid var(--rule-strong); background: var(--bg-raised); color: var(--ink); min-width: 0; flex: 1 1 10rem; max-width: 18rem; }
[data-widget].w ul.cp-list { list-style: none; margin: 0; padding: 0; max-height: 30rem; overflow-y: auto; border: 1px solid var(--rule); border-radius: 8px; background: var(--panel); }
[data-widget].w ul.cp-list li { margin: 0; padding: 0; }
.cp-item { display: flex; flex-direction: column; gap: .05rem; width: 100%; box-sizing: border-box; text-align: left; font: inherit; font-size: .8rem; padding: .3rem .6rem; border: 0; border-bottom: 1px solid var(--rule); background: transparent; color: var(--ink); cursor: pointer; }
.cp-item:hover { background: var(--bg-raised); }
.cp-item.on { background: var(--accent-soft); }
.cp-item:focus-visible { outline: 2px solid var(--accent); outline-offset: -2px; }
.cp-name { font-family: var(--mono); font-size: .76rem; overflow-wrap: anywhere; }
.cp-tag { font-size: .68rem; font-weight: 650; letter-spacing: .02em; color: var(--muted); overflow-wrap: anywhere; }
.cp-tag.pass { color: var(--good); } .cp-tag.error { color: var(--py); } .cp-tag.abort { color: var(--bad); } .cp-tag.reject { color: var(--accent); }
.cp-detail { min-width: 0; }
.cp-head { display: flex; flex-wrap: wrap; gap: .3rem .8rem; align-items: baseline; margin-bottom: .5rem; }
.cp-head b { font-family: var(--mono); font-size: .86rem; overflow-wrap: anywhere; }
.cp-head code { font-size: .78rem; }
.cp-rule { font-size: .84rem; color: var(--ink-soft); margin: 0 0 .7rem; }
.cp-sub { font-size: .72rem; font-weight: 650; text-transform: uppercase; letter-spacing: .06em; color: var(--muted); margin: .9rem 0 .35rem; }
.cp-pre { font-family: var(--mono); font-size: .76rem; line-height: 1.5; background: var(--code-bg); border: 1px solid var(--rule); border-radius: 8px; padding: .55rem .75rem; margin: 0; overflow: auto; max-height: 22rem; white-space: pre; }
.cp-pre.py { border-left: 3px solid var(--py); }
.cp-pre.accent { border-left: 3px solid var(--accent); }
.cp-count { font-size: .8rem; color: var(--muted); }
.cp-kinds { flex-wrap: wrap; max-width: 100%; }
.cp-kinds button { flex: 1 0 auto; }
@media (max-width: 40rem) {
  .cp-wrap { grid-template-columns: minmax(0, 1fr); }
  [data-widget].w ul.cp-list { max-height: 14rem; }
  .cp-search { max-width: none; }
}
`;

// The evidence block for one program: what the other side said.
function evidence(file, all) {
  const parts = [];
  const py = file.py;
  if (file.kind === "pass") {
    parts.push(h("p", { class: "cp-sub" }, "CPython stdout: the bytes the ELF must print"));
    parts.push(h("pre", { class: "cp-pre py" }, py.out === "" ? "(no output)" : py.out + (py.truncated ? "\n… (cut here)" : "")));
    parts.push(h("p", { class: "w-note" }, `CPython exit status ${py.rc}.`));
  } else if (file.kind === "error") {
    parts.push(h("p", { class: "cp-sub" }, "CPython: last line of stderr"));
    parts.push(h("pre", { class: "cp-pre py" }, py.err || "(empty)"));
    parts.push(h("p", { class: "w-note" },
      `CPython exit status ${py.rc}. The ELF must exit non-zero and its stderr must contain `, h("code", {}, file.detail), ", for example ",
      h("code", {}, `aython: ${file.detail}`), "."));
  } else if (file.kind === "abort") {
    parts.push(h("p", { class: "cp-sub" }, "What CPython does instead (recorded at build time, not compared)"));
    const shown = py.rc === 0 ? (py.out === "" ? "(no output)" : py.out) : py.err;
    parts.push(h("pre", { class: "cp-pre py" }, shown + (py.truncated ? "\n… (cut here)" : "")));
    parts.push(h("p", { class: "w-note" },
      py.rc === 0 ? "CPython runs it to exit status 0. " : `CPython fails too, with exit status ${py.rc}. `,
      "The ELF must abort with ", h("code", {}, `aython: ${file.detail}`), "."));
  } else if (file.kind === "reject") {
    parts.push(h("p", { class: "cp-sub" }, "The frontend's refusal (frontend.compile_source, at build time)"));
    parts.push(h("pre", { class: "cp-pre accent" }, file.refusal || "(accepted: this would fail the check)"));
  } else if (file.kind === "skip") {
    const stem = file.name.replace(/\.py$/, "");
    const users = all.filter((f) => f !== file && new RegExp(`\\b${stem}\\b`).test(f.source));
    parts.push(h("p", { class: "cp-sub" }, "Imported by"));
    parts.push(users.length
      ? h("p", { class: "w-note" }, ...users.flatMap((u, i) => [i ? ", " : "", h("code", {}, u.name)]))
      : h("p", { class: "w-note" }, "No corpus file names it."));
  }
  return parts;
}

export default async function mount(el) {
  const data = await loadData("judgecorpus");
  const files = data.files;
  const counts = Object.fromEntries(KINDS.map((k) => [k, k === "all" ? files.length : files.filter((f) => f.kind === k).length]));
  let kind = KINDS.includes(el.dataset.kind) ? el.dataset.kind : "all";
  let query = "";
  let shown = [];
  let current = files.find((f) => f.name === el.dataset.file) || null;

  const listId = uid("cp-list");
  const list = h("ul", { class: "cp-list", id: listId, "aria-label": "Corpus programs" });
  const count = h("span", { class: "cp-count", "aria-live": "polite" });
  const detail = h("div", { class: "cp-detail", "aria-live": "polite" });
  const search = h("input", {
    type: "search", class: "cp-search", placeholder: "Search names and source", "aria-label": "Search corpus names and source",
    "aria-controls": listId,
    oninput: () => { query = search.value.trim().toLowerCase(); render(); },
  });
  const filter = seg(KINDS.map((k) => ({ value: k, label: `${k} ${counts[k]}` })), kind, (v) => { kind = v; render(); });
  filter.classList.add("cp-kinds");

  function select(file, focus) {
    current = file;
    for (const b of list.querySelectorAll(".cp-item")) {
      const on = b.dataset.name === (file && file.name);
      b.classList.toggle("on", on);
      b.setAttribute("aria-current", on ? "true" : "false");
      if (on && focus) b.focus();
    }
    detail.replaceChildren(...(file ? [
      h("div", { class: "cp-head" },
        h("b", {}, file.name),
        h("code", {}, `# mvp: ${file.detail ? `${file.kind}:${file.detail}` : file.kind}`),
        file.argv.length ? h("code", {}, `# mvp-argv: ${file.argv.join(" ")}`) : null),
      h("p", { class: "cp-rule" }, KIND_RULES[file.kind] || ""),
      h("p", { class: "cp-sub" }, "Source"),
      h("pre", { class: "cp-pre" }, file.source.replace(/\n$/, "")),
      ...evidence(file, files),
    ] : [h("p", { class: "w-note" }, "No program matches.")]));
  }

  function render() {
    shown = files.filter((f) => (kind === "all" || f.kind === kind)
      && (!query || f.name.toLowerCase().includes(query) || f.source.toLowerCase().includes(query)));
    list.replaceChildren(...shown.slice(0, MAX_LIST).map((f) => h("li", {},
      h("button", { type: "button", class: "cp-item", "data-name": f.name, onclick: () => select(f, false) },
        h("span", { class: "cp-name" }, f.name),
        h("span", { class: `cp-tag ${f.kind}` }, f.detail ? `${f.kind}:${f.detail}` : f.kind)))));
    count.textContent = `${shown.length} of ${files.length} programs`;
    select(shown.includes(current) ? current : shown[0] || null, false);
  }

  // Up/Down/Home/End walk the visible list.
  list.addEventListener("keydown", (event) => {
    const keys = { ArrowDown: 1, ArrowUp: -1, Home: -Infinity, End: Infinity };
    if (!(event.key in keys) || !shown.length) return;
    event.preventDefault();
    const at = Math.max(0, shown.indexOf(current));
    const step = keys[event.key];
    const next = step === -Infinity ? 0 : step === Infinity ? Math.min(shown.length, MAX_LIST) - 1
      : Math.min(Math.min(shown.length, MAX_LIST) - 1, Math.max(0, at + step));
    select(shown[next], true);
  });

  el.append(
    h("div", { class: "w-controls" }, h("span", { class: "w-label" }, "Kind"), filter, search, count),
    h("div", { class: "cp-wrap" }, list, detail),
    h("p", { class: "w-note" }, `CPython ${data.python} ran the pass, error and abort programs when this page was built, through the judge's own drivers; the judge in CI runs python3 the same way. No aython executable was run to make this figure.`),
  );
  render();
}
