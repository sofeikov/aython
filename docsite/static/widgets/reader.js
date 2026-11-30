// The Assembly reader: a corpus program's Python, the assembly the real frontend
// and codegen emit for it, and the runtime helpers that assembly calls, linked
// line to line.
//
// Select a Python line and the assembly its statement produced is marked: lines
// the statement emitted itself in the accent colour, lines emitted by statements
// nested inside it (a loop body, a function body) more faintly. Select an
// assembly line and the Python statement that emitted it is marked. Every
// `call X` or jump into runtime.s is a button that opens that helper in the right
// pane; a jump or call to a label in the same listing (`jne .Lif_end_2`,
// `call fn_fib`) moves to that label.
//
// Data: data/examples.json, written by docsite/figures/examples.py at build time.
// The statement owning each assembly line comes from docsite/figures/_spans.py,
// which brackets src/aython/codegen.py's `_emit_stmt`, `_emit_function`,
// `_emit_def_defaults` and `_emit_class_defaults` with markers for one run and
// proves the assembly without them is byte-identical to what `aython run`
// assembles. When those emitters, or the data's shape in examples.py, change,
// this file changes with them. Helper excerpts are cut from runtime.s by
// docsite/sources.py `Repo.runtime_excerpt`.
//
// Attributes: data-repo, the repository's GitHub URL, for the helper source link.
//
// Keyboard: the program picker is a native <select>. The Python pane and the
// assembly pane are each one tab stop: Up/Down move the selected line (Python:
// to the previous/next line that produced code), Page Up/Page Down move ten
// lines, Home/End go to the first/last line, and in the assembly pane Enter
// follows the selected line's call or jump. Helper buttons above the right pane
// are ordinary buttons.

import { h, loadData } from "./util.js";

export const css = `
.rd-pick { display: flex; flex-wrap: wrap; gap: .5rem .8rem; align-items: center; }
.rd-pick .w-select { min-width: 0; flex: 1 1 14rem; }
.rd-title { font-weight: 650; }
.rd-wrap { container-type: inline-size; }
.rd-panes { display: grid; gap: .9rem; grid-template-columns: minmax(0, 1fr); margin-top: 1rem; }
@container (min-width: 44rem) { .rd-panes { grid-template-columns: minmax(0, 1fr) minmax(0, 1.4fr); } .rd-panes > :last-child { grid-column: 1 / -1; } }
@container (min-width: 64rem) { .rd-panes { grid-template-columns: minmax(0, 1fr) minmax(0, 1.45fr) minmax(0, 1.2fr); } .rd-panes > :last-child { grid-column: auto; } }
.rd-pane { min-width: 0; display: flex; flex-direction: column; }
.rd-pane h3 { margin: 0 0 .4rem; font-size: .74rem; font-weight: 650; letter-spacing: .06em; text-transform: uppercase; color: var(--muted); }
.rd-scroll { position: relative; overflow: auto; max-height: 34rem; min-height: 8rem; background: var(--code-bg);
  border: 1px solid var(--rule); border-radius: 10px; padding: .45rem 0; font-family: var(--mono); font-size: .74rem; line-height: 1.5; }
@media (max-width: 61.99rem) { .rd-scroll { max-height: 55vh; } }
.rd-scroll:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
.rd-file { position: sticky; top: -.45rem; z-index: 1; background: var(--code-bg); color: var(--muted); font-family: var(--sans);
  font-size: .72rem; font-weight: 650; padding: .3rem .7rem; border-bottom: 1px solid var(--rule); }
.rd-file + .rd-l { margin-top: .2rem; }
.rd-l { display: flex; white-space: pre; padding: 0 .7rem 0 0; cursor: default; border-left: 3px solid transparent; }
.rd-l.code-line { cursor: pointer; }
.rd-l .rd-n { flex: none; width: 2.7rem; padding-right: .7rem; text-align: right; color: var(--muted); user-select: none; font-variant-numeric: tabular-nums; }
.rd-l.none { opacity: .55; }
.rd-l.soft { background: var(--panel); border-left-color: var(--rule-strong); }
.rd-l.on { background: var(--accent-soft); border-left-color: var(--accent); }
.rd-l.cur { box-shadow: inset 0 0 0 1px var(--accent); }
.rd-sym { font: inherit; padding: 0; border: 0; background: none; cursor: pointer; color: var(--accent); text-decoration: underline dotted; text-underline-offset: 2px; }
.rd-sym.label { color: var(--alt); }
.rd-sym:hover { text-decoration-style: solid; }
.rd-chips { display: flex; flex-wrap: wrap; gap: .3rem; margin-bottom: .45rem; }
.rd-chip { font-family: var(--mono); font-size: .72rem; padding: .18rem .45rem; border-radius: 6px; border: 1px solid var(--rule-strong);
  background: var(--bg-raised); color: var(--ink-soft); cursor: pointer; }
.rd-chip.featured { border-color: var(--accent); }
.rd-chip.on { background: var(--ink); color: var(--bg); border-color: var(--ink); }
.rd-src { font-size: .76rem; color: var(--muted); margin: 0 0 .4rem; }
.rd-src a { color: inherit; }
.rd-status { min-height: 2.6em; }
`;

// Lines the selection keeps visible above the first marked line when a pane scrolls to it.
const SCROLL_MARGIN_LINES = 2;
// How far Page Up/Page Down move the selection.
const PAGE_LINES = 10;
// Value of `owner` and of a statement's file index meaning "none".
const NONE = -1;
// Edge kinds, as docsite/figures/examples.py writes them.
const EDGE_HELPER = "helper";

function scrollToLine(pane, line) {
  // Bring `line` into view inside its own pane without scrolling the page.
  if (!line) return;
  const top = line.offsetTop - SCROLL_MARGIN_LINES * line.offsetHeight;
  const bottom = line.offsetTop + line.offsetHeight;
  if (line.offsetTop < pane.scrollTop || bottom > pane.scrollTop + pane.clientHeight) pane.scrollTop = Math.max(0, top);
}

function plural(n, one, many) {
  return `${n} ${n === 1 ? one : many}`;
}

// Statement index -> the assembly line indices it emitted itself, and those its nested statements emitted.
function indexOwners(ex) {
  const direct = ex.stmts.map(() => []);
  const nested = ex.stmts.map(() => []);
  ex.owner.forEach((o, i) => {
    if (o === NONE) return;
    direct[o].push(i);
    for (const a of ex.stmts[o].anc) nested[a].push(i);
  });
  return { direct, nested };
}

// For a source line, the innermost statement that produced code and contains it.
function stmtAt(ex, file, line) {
  let best = NONE;
  ex.stmts.forEach((s, i) => {
    if (s.f !== file || line < s.a || line > s.b) return;
    if (best === NONE || s.anc.length > ex.stmts[best].anc.length) best = i;
  });
  return best;
}

function helperPane(helpers, repo) {
  // The right pane: the program's helpers as buttons, and the open one's code.
  const chips = h("div", { class: "rd-chips", role: "group", "aria-label": "Runtime helpers this program calls" });
  const src = h("p", { class: "rd-src" });
  const body = h("div", { class: "rd-scroll", tabindex: "0", "aria-label": "Runtime helper source" });
  let current = null;
  const open = (name) => {
    const helper = helpers[name];
    if (!helper) return;
    current = name;
    for (const chip of chips.children) chip.classList.toggle("on", chip.dataset.sym === name);
    const link = repo ? `${repo}/blob/main/runtime.s#L${helper.first}-L${helper.last}` : null;
    src.replaceChildren(h("b", {}, name), ` · runtime.s lines ${helper.first}–${helper.last} `,
      link ? h("a", { href: link }, "(source)") : null);
    body.replaceChildren(...helper.lines.map((html, i) =>
      h("div", { class: "rd-l" }, h("span", { class: "rd-n" }, String(helper.first + i)), h("span", { html }))));
    body.scrollTop = 0;
  };
  const setChips = (ex) => {
    const featured = new Set(ex.featured);
    const order = [...ex.featured, ...ex.used.filter((n) => !featured.has(n))];
    chips.replaceChildren(...order.map((name) => h("button", {
      type: "button", class: `rd-chip${featured.has(name) ? " featured" : ""}`, "data-sym": name,
      onclick: () => open(name),
    }, name)));
    open(ex.featured[0] || order[0]);
  };
  const el = h("div", { class: "rd-pane" }, h("h3", {}, "Runtime helper"), chips, src, body);
  return { el, open, setChips, get current() { return current; } };
}

export default async function mount(el) {
  const { examples, helpers } = await loadData("examples");
  const repo = el.dataset.repo || "";
  const select = h("select", { class: "w-select", id: "rd-program", "aria-label": "Program" },
    examples.map((ex, i) => h("option", { value: i }, `${ex.title} — ${ex.name}`)));
  const note = h("p", { class: "w-note" });
  const status = h("p", { class: "w-note rd-status", "aria-live": "polite" });
  const pyScroll = h("div", { class: "rd-scroll", tabindex: "0", "aria-label": "Python source. Up and Down move between lines that produced code." });
  const asmScroll = h("div", { class: "rd-scroll", tabindex: "0", "aria-label": "Generated assembly. Up and Down move the selected line; Enter follows a call or jump." });
  const right = helperPane(helpers, repo);
  const panes = h("div", { class: "rd-panes" },
    h("div", { class: "rd-pane" }, h("h3", {}, "Python"), pyScroll),
    h("div", { class: "rd-pane" }, h("h3", {}, "Generated assembly"), asmScroll),
    right.el);
  el.append(h("div", { class: "rd-pick" }, h("label", { class: "w-label", for: "rd-program" }, "Program"), select), note,
    h("div", { class: "rd-wrap" }, panes), status);

  // State for the program on show.
  let ex = null, owners = null, pyRows = [], asmRows = [], marked = [], edgeAt = new Map();
  let pyCursor = NONE, asmCursor = NONE;

  const clearMarks = () => {
    for (const row of marked) row.classList.remove("on", "soft", "cur");
    marked = [];
  };
  const mark = (row, cls) => { if (row) { row.classList.add(cls); marked.push(row); } };

  // Mark the Python header lines of statement `s` (the whole statement when simple).
  const markPython = (s, cls) => {
    const st = ex.stmts[s];
    if (!st || st.f === NONE) return null;
    let first = null;
    for (const row of pyRows) {
      if (row.file === st.f && row.line >= st.h[0] && row.line <= st.h[1]) { mark(row.el, cls); first = first || row.el; }
    }
    return first;
  };

  const describe = (s, prefix) => {
    const st = ex.stmts[s];
    const own = owners.direct[s], inner = owners.nested[s];
    const calls = new Set();
    for (const i of [...own, ...inner]) {
      const edge = edgeAt.get(i);
      if (edge && edge[1] === EDGE_HELPER) calls.add(edge[2]);
    }
    const where = st.f === NONE ? "a statement the frontend wrote" : `${ex.files[st.f].path} line ${st.a}`;
    const inside = inner.length ? `, plus ${inner.length} from the statements nested inside it` : "";
    const names = [...calls];
    const helperText = names.length ? ` Runtime helpers reached: ${names.slice(0, 8).join(", ")}${names.length > 8 ? `, and ${names.length - 8} more` : ""}.` : "";
    status.textContent = `${prefix}${where}: ${plural(own.length, "assembly line", "assembly lines")} of its own${inside}.${helperText}`;
  };

  const selectPython = (rowIndex, scroll = true) => {
    clearMarks();
    pyCursor = rowIndex;
    const row = pyRows[rowIndex];
    if (!row) return;
    mark(row.el, "cur");
    const s = stmtAt(ex, row.file, row.line);
    if (s === NONE) {
      const where = `${ex.files[row.file].path} line ${row.line}`;
      status.textContent = ex.files[row.file].imports.includes(row.line)
        ? `${where} is an import. It emits nothing itself: the frontend put the imported module's statements here, and they are marked in that module's own file.`
        : `${where} produced no assembly of its own: a comment, a blank line, or part of a statement that starts elsewhere.`;
      return;
    }
    markPython(s, "on");
    let first = null;
    for (const i of owners.direct[s]) { mark(asmRows[i], "on"); first = first === null ? i : Math.min(first, i); }
    for (const i of owners.nested[s]) { mark(asmRows[i], "soft"); first = first === null ? i : Math.min(first, i); }
    if (scroll && first !== null) scrollToLine(asmScroll, asmRows[first]);
    describe(s, "");
  };

  const selectAsm = (i, scroll = true) => {
    clearMarks();
    asmCursor = i;
    if (!asmRows[i]) return;
    mark(asmRows[i], "cur");
    const s = ex.owner[i];
    if (s === NONE) {
      status.textContent = `Assembly line ${i + 1} belongs to no statement: file directives, main_main's own prologue and epilogue, or the data sections.`;
      return;
    }
    for (const j of owners.direct[s]) mark(asmRows[j], "on");
    const first = markPython(s, "on");
    if (scroll && first) scrollToLine(pyScroll, first);
    describe(s, `Assembly line ${i + 1} was emitted by `);
  };

  const follow = (kind, target) => {
    if (kind === EDGE_HELPER) { right.open(target); return; }
    const line = ex.labels[target];
    if (line === undefined) return;
    selectAsm(line, false);
    scrollToLine(asmScroll, asmRows[line]);
  };

  const show = (index) => {
    ex = examples[index];
    owners = indexOwners(ex);
    edgeAt = new Map(ex.edges.map((e) => [e[0], e]));
    marked = [];
    note.innerHTML = ex.note;
    pyRows = [];
    const pyChildren = [];
    ex.files.forEach((file, f) => {
      pyChildren.push(h("div", { class: "rd-file" }, file.path));
      file.lines.forEach((html, n) => {
        const line = n + 1;
        const hasCode = stmtAt(ex, f, line) !== NONE;
        const rowIndex = pyRows.length;
        const row = h("div", { class: `rd-l${hasCode ? " code-line" : " none"}`, onclick: () => selectPython(rowIndex) },
          h("span", { class: "rd-n" }, String(line)), h("span", { html: html || " " }));
        pyRows.push({ el: row, file: f, line, hasCode });
        pyChildren.push(row);
      });
    });
    pyScroll.replaceChildren(...pyChildren);
    asmRows = ex.asm.map((html, i) => h("div", { class: "rd-l code-line", onclick: (event) => {
      const sym = event.target.closest(".rd-sym");
      if (sym) { follow(sym.classList.contains("helper") ? EDGE_HELPER : "label", sym.dataset.sym); return; }
      selectAsm(i);
    } }, h("span", { class: "rd-n" }, String(i + 1)), h("span", { html: html || " " })));
    asmScroll.replaceChildren(...asmRows);
    pyScroll.scrollTop = 0;
    asmScroll.scrollTop = 0;
    right.setChips(ex);
    const firstCode = pyRows.findIndex((r) => r.hasCode);
    if (firstCode !== NONE) selectPython(firstCode);
  };

  pyScroll.addEventListener("keydown", (event) => {
    const step = { ArrowDown: 1, ArrowUp: -1, PageDown: PAGE_LINES, PageUp: -PAGE_LINES }[event.key];
    let target = NONE;
    if (step) {
      // Move by whole lines that produced code; Page keys move about ten of them.
      const direction = Math.sign(step);
      let left = Math.abs(step), i = pyCursor === NONE ? -1 : pyCursor;
      while (left > 0) {
        let j = i + direction;
        while (j >= 0 && j < pyRows.length && !pyRows[j].hasCode) j += direction;
        if (j < 0 || j >= pyRows.length) break;
        i = j; left -= 1;
      }
      target = i;
    } else if (event.key === "Home") target = pyRows.findIndex((r) => r.hasCode);
    else if (event.key === "End") target = pyRows.length - 1 - [...pyRows].reverse().findIndex((r) => r.hasCode);
    else return;
    event.preventDefault();
    if (target >= 0 && target !== pyCursor) { selectPython(target); scrollToLine(pyScroll, pyRows[target].el); }
  });

  asmScroll.addEventListener("keydown", (event) => {
    const last = asmRows.length - 1;
    const at = asmCursor === NONE ? -1 : asmCursor;
    let target = NONE;
    if (event.key === "ArrowDown") target = Math.min(last, at + 1);
    else if (event.key === "ArrowUp") target = Math.max(0, at - 1);
    else if (event.key === "PageDown") target = Math.min(last, at + PAGE_LINES);
    else if (event.key === "PageUp") target = Math.max(0, at - PAGE_LINES);
    else if (event.key === "Home") target = 0;
    else if (event.key === "End") target = last;
    else if (event.key === "Enter") {
      const edge = edgeAt.get(at);
      if (edge) { event.preventDefault(); follow(edge[1], edge[2]); }
      return;
    } else return;
    event.preventDefault();
    selectAsm(target, true);
    scrollToLine(asmScroll, asmRows[target]);
  });

  select.addEventListener("change", () => show(Number(select.value)));
  show(0);
}
