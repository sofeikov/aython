// Source, token stream and syntax tree of a corpus program, as the self-hosted
// track's references produce them. Pointing at a token (or tabbing to it)
// highlights the bytes it came from; pointing at a statement's tree highlights
// its source lines.
//
// Rules come from the repository, not from this file:
// - the tokens are `aython tokdump` output (src/aython/tokdump.py tokenize_bytes),
//   the rules parser/tok.s must reproduce byte for byte, as CI checks;
// - the trees are `aython sexpdump` output (src/aython/sexpdump.py dump_source,
//   _Dumper.statement), what parser/parse.s's .Pprint must print;
// - the spans are found at build time by docsite/figures/tokens.py, which walks
//   the source alongside the token lines and stops the build if they disagree.
// This file draws what data/tokens.json holds and decides nothing; when the shape
// of that data changes in figures/tokens.py, this file changes with it.
//
// Data: data/tokens.json, {"programs": [{"name", "path", "note", "source",
//   "tokens": [{"kind", "text", "start", "end"}], "token_lines": [str],
//   "statements": [{"sexp", "tree", "first", "last"}]}]}.
// Attributes: data-program  the file name to show first (default: the first).
// Keyboard: the program picker is a native <select>, the view switch is buttons.
// Tab reaches the token list, where the arrow keys move between tokens and
// Home/End jump to the first and last; each statement card is focusable (which
// highlights its lines) and its tree is made of native <details>.

import { h, seg, loadData, uid } from "./util.js";

export const css = `
.tk-note { margin: 0 0 .9rem !important; color: var(--muted); font-size: .86rem; }
.tk-grid { display: grid; gap: 1rem; grid-template-columns: minmax(0, 1fr); }
@media (min-width: 48rem) { .tk-grid { grid-template-columns: minmax(0, 1fr) minmax(0, 1fr); } }
.tk-pane { min-width: 0; }
.tk-pane h3 { margin: 0 0 .4rem; font-size: .74rem; font-weight: 650; letter-spacing: .06em; text-transform: uppercase; color: var(--muted); }
.tk-src { margin: 0; padding: .6rem 0; max-height: 26rem; }
.tk-line { display: block; white-space: pre; padding: 0 .8rem 0 0; border-left: 3px solid transparent; }
.tk-line.on { background: var(--accent-soft); border-left-color: var(--accent); }
.tk-ln { display: inline-block; width: 2.4rem; padding-right: .6rem; text-align: right; color: var(--muted); user-select: none; }
.tk-s { border-radius: 3px; }
.tk-s.on { background: var(--accent); color: var(--bg); }
.tk-s.zero { display: inline-block; width: 0; height: 1.1em; vertical-align: -.2em; }
.tk-s.zero.on { width: 2px; background: var(--accent); }
.tk-s.nl.on::before { content: "\\21B5"; }
.tk-toks { display: flex; flex-wrap: wrap; gap: 4px; align-content: flex-start; max-height: 26rem; overflow-y: auto; padding: .5rem; background: var(--code-bg); border: 1px solid var(--rule); border-radius: 8px; }
.tk-row { display: flex; flex-wrap: wrap; gap: 4px; width: 100%; }
.tk-t { font: inherit; font-family: var(--mono); font-size: .74rem; line-height: 1.2; padding: .22rem .4rem; border-radius: 5px; cursor: pointer;
  border: 1px solid var(--rule-strong); background: var(--bg-raised); color: var(--ink); }
.tk-t small { font-family: var(--sans); font-size: .6rem; font-weight: 650; letter-spacing: .04em; color: var(--muted); margin-right: .3rem; }
.tk-t.NAME { border-color: var(--accent); }
.tk-t.INT, .tk-t.STR { border-color: var(--alt); }
.tk-t.marker { border-style: dashed; color: var(--muted); font-family: var(--sans); font-size: .64rem; font-weight: 650; letter-spacing: .04em; }
.tk-t.on, .tk-t:focus-visible { background: var(--accent); border-color: var(--accent); color: var(--bg); outline: none; }
.tk-t.on small, .tk-t:focus-visible small { color: var(--bg); }
.tk-raw { margin: 0; padding: .6rem .8rem; max-height: 26rem; white-space: pre; }
.tk-read { margin-top: .7rem !important; min-height: 1.5em; font-size: .86rem; }
.tk-read code { font-size: .82rem; }
.tk-tree { margin-top: 1.1rem; }
.tk-treehead { margin: 0 0 .2rem !important; font-size: .74rem; font-weight: 650; letter-spacing: .06em; text-transform: uppercase; color: var(--muted); }
.tk-stmt { border: 1px solid var(--rule); border-radius: 8px; padding: .45rem .7rem; margin-top: .5rem; font-family: var(--mono); font-size: .76rem; line-height: 1.6; background: var(--bg-raised); outline: none; }
.tk-stmt:hover, .tk-stmt:focus, .tk-stmt:focus-within { border-color: var(--accent); }
.tk-stmt > .tk-lines { font-family: var(--sans); font-size: .68rem; font-weight: 650; letter-spacing: .05em; text-transform: uppercase; color: var(--muted); display: block; margin-bottom: .15rem; }
.tk-stmt details { margin: 0; }
.tk-stmt summary { cursor: pointer; list-style-position: outside; }
.tk-stmt summary::marker { color: var(--muted); }
.tk-kids { list-style: none; margin: 0; padding-left: 1.1rem; border-left: 1px dashed var(--rule-strong); margin-left: .25rem; }
.tk-kids > li { margin: 0; padding: 0; }
.tk-head { color: var(--accent); font-weight: 650; }
.tk-leaf { color: var(--ink); }
.tk-atom { color: var(--alt); }
.tk-flat { white-space: pre-wrap; word-break: break-word; }
`;

// Marker tokens have no text; their chip shows the kind instead.
const MARKERS = new Set(["NEWLINE", "INDENT", "DEDENT", "EOF"]);
// Statement trees deeper than this start folded, so long ones stay readable.
const OPEN_DEPTH = 4;

// "x" for a text token, "INDENT" for a marker: what a chip and the readout show.
function tokenLabel(token) {
  return MARKERS.has(token.kind) ? token.kind : token.text;
}

// 1-based line and column of an offset.
function where(lineStarts, offset) {
  let line = 0;
  while (line + 1 < lineStarts.length && lineStarts[line + 1] <= offset) line += 1;
  return { line: line + 1, col: offset - lineStarts[line] + 1 };
}

// The source pane: one element per line, each token's bytes in a span of its own.
// Returns the pane and, per token index, the span that shows it.
function sourcePane(program, onPoint) {
  const src = program.source;
  const lines = src.split("\n");
  if (lines[lines.length - 1] === "") lines.pop();
  const starts = [];
  let offset = 0;
  for (const line of lines) { starts.push(offset); offset += line.length + 1; }
  const byLine = lines.map(() => []);
  program.tokens.forEach((token, i) => {
    // A span at or past the end belongs to the last line (EOF, final DEDENTs).
    const { line } = where(starts, Math.min(token.start, Math.max(0, src.length - 1)));
    byLine[Math.min(line, lines.length) - 1].push(i);
  });
  const spanOf = [];
  const lineEls = lines.map((text, n) => {
    const start = starts[n], end = start + text.length;
    const parts = [h("span", { class: "tk-ln" }, String(n + 1))];
    let at = start;
    for (const i of byLine[n].slice().sort((a, b) => program.tokens[a].start - program.tokens[b].start || a - b)) {
      const token = program.tokens[i];
      // Clamped to the line: EOF and the final DEDENTs sit past the last newline.
      const from = Math.min(Math.max(token.start, at), end);
      if (from > at) parts.push(src.slice(at, from));
      const visibleEnd = Math.min(token.end, end);
      const text = src.slice(from, visibleEnd);
      const cls = token.kind === "NEWLINE" ? "tk-s nl" : text.length ? "tk-s" : "tk-s zero";
      const span = h("span", { class: cls, onmouseenter: () => onPoint(i) }, text);
      spanOf[i] = span;
      parts.push(span);
      at = Math.max(at, visibleEnd);
    }
    if (at < end) parts.push(src.slice(at, end));
    return h("span", { class: "tk-line" }, parts);
  });
  const pre = h("pre", { class: "w-code tk-src", tabindex: "0", "aria-label": `Source of ${program.name}` }, lineEls);
  return { pre, spanOf, lineEls, starts };
}

// One statement's tree. A list of atoms only, like (name n), is one leaf;
// anything else is a <details> whose summary is the head and whose children nest.
function treeNode(node, depth) {
  if (!Array.isArray(node)) return h("span", { class: "tk-atom" }, node);
  if (node.every((part) => !Array.isArray(part))) {
    return h("span", { class: "tk-leaf" }, `(${node.join(" ")})`);
  }
  const atoms = [];
  let i = 0;
  while (i < node.length && !Array.isArray(node[i])) { atoms.push(node[i]); i += 1; }
  const [head, ...rest] = atoms;
  const kids = node.slice(i).map((child) => h("li", {}, treeNode(child, depth + 1)));
  return h("details", { open: depth < OPEN_DEPTH },
    h("summary", {}, "(", h("span", { class: "tk-head" }, head || ""), rest.length ? ` ${rest.join(" ")}` : ""),
    h("ul", { class: "tk-kids" }, kids));
}

export default async function mount(el) {
  const { programs } = await loadData("tokens");
  if (!programs || !programs.length) throw new Error("tokens: no programs");
  let current = Math.max(0, programs.findIndex((p) => p.name === el.dataset.program));
  let view = "chips";
  const note = h("p", { class: "tk-note" });
  const body = h("div");
  const read = h("p", { class: "tk-read w-note", "aria-live": "polite" });
  // A native select, not a segmented control: five file names do not fit a phone's width in one row.
  const pickId = uid("tk-pick");
  const picker = h("select", { class: "w-select", id: pickId, onchange: () => { current = Number(picker.value); draw(); } },
    programs.map((p, i) => h("option", { value: String(i), selected: i === current }, p.name)));
  const viewSeg = seg([{ value: "chips", label: "Tokens" }, { value: "raw", label: "As tokdump prints them" }], view,
    (v) => { view = v; draw(); });
  el.append(
    h("div", { class: "w-controls" }, h("label", { class: "w-label", for: pickId }, "Program"), picker),
    note, body,
    h("div", { class: "w-controls bottom" }, h("span", { class: "w-label" }, "Right pane"), viewSeg),
    read,
  );

  function draw() {
    const program = programs[current];
    note.textContent = program.note;
    let chosen = -1;
    const { pre, spanOf, lineEls, starts } = sourcePane(program, (i) => point(i, false));
    const chips = [];

    // Highlight token i in both panes and say what it is.
    function point(i, focus) {
      if (chosen >= 0) { chips[chosen]?.classList.remove("on"); spanOf[chosen]?.classList.remove("on"); }
      chosen = i;
      const token = program.tokens[i];
      chips[i]?.classList.add("on");
      spanOf[i]?.classList.add("on");
      chips.forEach((chip, n) => chip.setAttribute("tabindex", n === i ? "0" : "-1"));
      if (focus) chips[i]?.focus();
      const a = where(starts, Math.min(token.start, program.source.length));
      const width = token.end - token.start;
      const place = width ? `line ${a.line}, ${width === 1 ? `column ${a.col}` : `columns ${a.col}–${a.col + width - 1}`}` : `line ${a.line}, before column ${a.col}`;
      read.replaceChildren(`Token ${i + 1} of ${program.tokens.length}: `, h("code", {}, program.token_lines[i]), ` — ${place}.`);
    }

    function lines(first, last, on) {
      for (let n = first; n <= last; n += 1) lineEls[n - 1]?.classList.toggle("on", on);
    }

    let right;
    if (view === "raw") {
      right = h("pre", { class: "w-code tk-raw", tabindex: "0", "aria-label": "Token lines" }, program.token_lines.join("\n"));
    } else {
      const listId = uid("tk");
      right = h("div", { class: "tk-toks", role: "group", id: listId, "aria-label": `Tokens of ${program.name}` });
      let row = h("div", { class: "tk-row" });
      program.tokens.forEach((token, i) => {
        const marker = MARKERS.has(token.kind);
        const chip = h("button", {
          type: "button", class: `tk-t ${token.kind}${marker ? " marker" : ""}`, tabindex: i === 0 ? "0" : "-1",
          "aria-label": program.token_lines[i],
          onmouseenter: () => point(i, false), onfocus: () => point(i, false), onclick: () => point(i, true),
          onkeydown: (event) => {
            const step = { ArrowRight: 1, ArrowDown: 1, ArrowLeft: -1, ArrowUp: -1 }[event.key];
            if (step) { event.preventDefault(); point(Math.max(0, Math.min(program.tokens.length - 1, i + step)), true); }
            else if (event.key === "Home") { event.preventDefault(); point(0, true); }
            else if (event.key === "End") { event.preventDefault(); point(program.tokens.length - 1, true); }
          },
        }, marker ? token.kind : [h("small", {}, token.kind), token.text === "" ? '""' : token.text]);
        chips.push(chip);
        row.append(chip);
        // One row per logical line: a NEWLINE ends it.
        if (token.kind === "NEWLINE") { right.append(row); row = h("div", { class: "tk-row" }); }
      });
      if (row.childNodes.length) right.append(row);
    }

    const tree = h("div", { class: "tk-tree" }, h("p", { class: "tk-treehead" }, `Syntax tree: ${program.statements.length} top-level statement${program.statements.length === 1 ? "" : "s"}, one sexp line each`),
      program.statements.map((stmt) => {
        const span = stmt.first === stmt.last ? `line ${stmt.first}` : `lines ${stmt.first}–${stmt.last}`;
        return h("div", {
          class: "tk-stmt", tabindex: "0", "aria-label": `Statement at ${span}: ${stmt.sexp}`,
          onmouseenter: () => lines(stmt.first, stmt.last, true), onmouseleave: () => lines(stmt.first, stmt.last, false),
          onfocusin: () => lines(stmt.first, stmt.last, true), onfocusout: () => lines(stmt.first, stmt.last, false),
        }, h("span", { class: "tk-lines" }, span), treeNode(stmt.tree, 0));
      }));

    body.replaceChildren(
      h("div", { class: "tk-grid" },
        h("div", { class: "tk-pane" }, h("h3", {}, program.path), pre),
        h("div", { class: "tk-pane" }, h("h3", {}, view === "raw" ? "aython tokdump" : `${program.tokens.length} tokens`), right)),
      tree);
    read.textContent = view === "raw"
      ? "These lines are the whole contract: parser/tok.s must print exactly these bytes for this file."
      : "Point at a token, or tab to the list and use the arrow keys.";
  }

  draw();
}
