# docsite

The aython documentation site: Markdown pages plus build-time data read from the repository, built into static HTML and published to GitHub Pages under `/aython/`. This file is the reference for writing pages, figure data and widgets.

## Build and preview

```bash
uv run docsite build                     # into build/site/
uv run docsite build --out build/mine    # into another directory
uv run docsite serve                     # build, serve at http://127.0.0.1:8000/aython/, rebuild on change
uv run docsite serve --port 8001 --out build/preview
uv run docsite -v build                  # debug logging
```

A build either succeeds completely or changes nothing: it assembles the site in `<out>.staging-<pid>` and swaps it in at the end. It refuses to replace a directory that an earlier build did not make. Builds into different `--out` directories can run at the same time; nothing is written outside the output directory and a private temporary directory.

`serve` serves the site under the same `/aython/` prefix GitHub Pages uses (from `base` in `site.toml`), redirects `/` there, answers unknown paths with the site's `404.html`, and rebuilds when any source changed before answering a page request. A failed rebuild is logged and the previous output keeps being served.

The build fails, naming the page, when:

- a page uses an undefined variable or a helper cannot find what it was asked for (a symbol, a label, a file, a function);
- a figure module's parse finds nothing;
- a relative link or asset in the output leads nowhere, or a `#fragment` names no id on its target page (`404.html` is not checked: its links start with `/aython/`).

## What is where

| Path | What it is |
|---|---|
| `site.toml` | Site settings and the list of pages, in navigation order |
| `pages/` | Page sources, Markdown run through Jinja first. `pages/404.md` is the not-found page (not listed in `site.toml`) |
| `templates/page.html.j2` | The one page template: top bar, chapter list, on-this-page list, pager, footer |
| `static/site.css` | Layout, typography, colour tokens, code and callout styles |
| `static/site.js` | Theme switch, copy buttons, table-of-contents highlight, and the loaders for diagrams, maths and widgets |
| `static/widgets.css` | Shared classes for widgets |
| `static/widgets/*.js` | One ES module per widget; `util.js` holds shared helpers |
| `figures/*.py` | Build-time data: each module's result is `data.<module>` in pages and optionally `data/<module>.json` |
| `helpers.py` | The functions pages call: `runtime(...)`, `emit(...)`, `quiz(...)` and the rest |
| `sources.py` | Reading the repository: runtime excerpts, cached codegen, Python definitions, CPython output |
| `markdown.py` | Markdown rendering: callouts, Mermaid, anchors, link rewriting |
| `build.py`, `serve.py`, `cli.py` | The build, the preview server, the command line |

## Adding a page

1. Write `pages/<name>.md` (or `pages/report/<name>.md`).
2. Add an entry to `site.toml`, in the position it should have in navigation:

   ```toml
   [[page]]
   path = "report/objects"        # URL path under the site root, no slashes at the ends; "" is home
   source = "report/objects.md"   # file under pages/
   title = "Objects in memory"    # the page's h1 and browser title
   label = "Objects in memory"    # shorter name for the chapter list (defaults to title)
   summary = "One or two sentences under the title, also the meta description."
   layout = "report"              # "home", "doc" or "report"
   math = false                   # optional: true makes $...$ maths on this page
   ```

3. Build. A Markdown file under `pages/` that `site.toml` does not list is reported as a warning and not built.

Layouts:

- `home`: no title block; the page's own Markdown is the whole page (`.hero`, `.cards`, `.stats` classes from `site.css` are available).
- `doc`: title, summary, reading time, on-this-page list.
- `report`: as `doc`, plus the numbered chapter list on the left and a previous/next pager. Report pages are numbered in `site.toml` order from 0; chapter 0 (`report/index.md`) is the overview.

The page template already prints the title (h1) and the summary. A page starts directly with its lede; do not repeat the title as a `#` heading.

The top bar's links (Get started, How it works, Assembly reader, Glossary, GitHub) are written in `templates/page.html.j2`, not generated from `site.toml`.

## Writing a page

### Markdown

CommonMark with tables, footnotes (`[^1]`), typographic quotes and dashes, and raw HTML.

- **Lede.** A report chapter opens with `<p class="lede">...</p>`. Markdown is not processed inside raw HTML, so use `<code>` and `<a>` there.
- **Headings.** `##` and `###` get an id (the slugified text, e.g. `## The header` gets `#the-header`) and a `#` link shown on hover. Every `##` appears in the page's "On this page" list. Use `##` for sections and `###` below; never `#`.
- **Links.** `[text](/report/objects/#the-header)` is a site link: a leading `/` is rewritten relative to the page, so it works under `/aython/` and locally. Write site links this way or as `[[ root ]]report/objects/` (inside raw HTML, use `[[ root ]]`). `[text](repo:runtime.s)` links to that path on GitHub (`https://github.com/sofeikov/aython/blob/main/runtime.s`); `repo:` works for directories and for `#L10-L20` line anchors.
- **Code fences.** ` ```python `, ` ```gas ` (or ` ```asm `) for GNU assembler, ` ```text `, ` ```bash `, any Pygments name. A fenced block gets a Copy button. Fences are for short illustrative snippets only; anything longer than a few lines, or anything that could go stale, comes from a helper below.
- **Tables.** Wrapped so they scroll sideways on a phone instead of widening the page.
- **Definition lists** for the glossary: raw `<dl><dt>Term</dt><dd>Definition, with <a href="[[ root ]]report/objects/">links</a>.</dd></dl>`.

### Callouts

```markdown
::: note Optional title
Body, in Markdown.
:::
```

Kinds: `note` (neutral), `aside` (a digression, blue edge), `warning` (a trap or a divergence from CPython, red), `takeaway` (the point of a section, accent colour). The title is optional.

### Diagrams

A Mermaid fence, with the caption on the fence line:

````markdown
```mermaid The pipeline from source text to an executable.
flowchart LR
  src[program.py] --> fe[frontend] --> cg[codegen] --> asm[as + cc] --> elf[ELF]
  class fe,cg accent
```
````

The caption becomes a numbered "Figure N." caption. Mermaid 11.4.1 is loaded from jsDelivr only on pages that have a diagram, and redrawn in the site's colours when the theme changes. Node classes `accent`, `py`, `good`, `bad` colour a node without defining styles (`class a,b accent`). Mermaid's `A[[subroutine]]` shape collides with the page delimiters; write it as `A[["[[" ]]subroutine]]` or avoid it.

### Maths

Off by default, because pages about shells and assembly say `$` for other reasons. A page with `math = true` in `site.toml` gets `$inline$` and `$$display$$` typeset by KaTeX 0.16.11, loaded only on that page.

### Templating

Before Markdown, each page is rendered by Jinja with square delimiters: `[[ expression ]]`, `[% statement %]`, `[# comment #]`. Undefined names fail the build.

A literal `[[` in a page (a nested Python list in a fence, a Mermaid subroutine shape) must be escaped: `[[ "[[" ]]`, or wrap the block in `[% raw %]...[% endraw %]`.

Variables every page sees:

| Name | What it is |
|---|---|
| `data` | Build-time data, one entry per module in `figures/` (below) |
| `root` | Relative path from this page to the site root: `""`, `"../"`, `"../../"` |
| `page` | This page: `path`, `title`, `label`, `summary`, `layout`, `chapter`, `url` |
| `pages` | Every page in `site.toml` order |
| `chapters` | The report's pages in order; `chapter.chapter` is its number |
| `site` | `site.toml`'s settings: `title`, `tagline`, `repo`, `base` |

Numbers that can change are never typed into a page: `[[ data.corpus.counts.pass ]]` programs, not "106 programs".

## Helpers: code and output from the repository

Helpers that return a listing return one HTML block starting with `<pre`. Put the call on a line of its own, with a blank line before and after, not indented and not inside a list item or raw HTML element. The listing is headed by where it came from (file, symbol or label, line range) and links there on GitHub.

| Call | Returns |
|---|---|
| `runtime(symbol, around=None, context=3)` | Listing of one exported helper of `runtime.s` |
| `emit(path, label=None, around=None, context=3)` | Listing of the assembly the real frontend and codegen emit for a program |
| `pydef(path, qualname)` | Listing of one Python function or class |
| `pyfile(path, lines=None)` | Listing of a whole Python file, or `lines="a-b"` of it |
| `asmfile(path, lines=None)` | Listing of a whole assembly file, or `lines="a-b"` of it |
| `python_output(path, allow_error=False)` | Text CPython prints for a corpus program |
| `runtime_text(symbol, around=None, context=3)` | Like `runtime`, as plain text (for `stepper(code=...)`) |
| `emit_text(path, label=None, around=None, context=3)` | Like `emit`, as plain text |
| `quiz(questions, title="Check yourself")` | A quiz widget (below) |
| `stepper(steps, code=None, lang="gas", title=None, state_title="State")` | A step-through widget (below) |

Paths are relative to the repository root.

**`runtime("int_add")`** cuts the helper out of `runtime.s`: from the comment lines and directives directly above its label (up to a blank line) to just before the next exported symbol's own header. Local labels inside it (`.Ladd_float`, `intnew_alloc`) stay with it. The symbol must be one `runtime.s` declares with `.globl` and defines with a label; `data.runtime.symbols` lists them.

**`emit("tests/mvp/pass_fn_fib.py", label="fn_fib")`** runs `frontend.compile_source` and `codegen.generate` over the program, exactly as `aython run` does, once per build however many pages ask. `label` keeps one label's block: for a global label (`main_main`, `fn_fib`) from its `.globl`/`.type`/`.p2align` lines to the next global label, so its `.L` labels come along; for a `.L` label (`.Lbody_fn_fib`), to the next label of any kind. A program the frontend refuses fails the build with the frontend's message.

**`around="call fn_fib", context=2`** (on `runtime`, `emit` and their `_text` forms) keeps only lines matching the regular expression, with `context` lines either side; separate runs are joined by a `...` line. With `label`, the label is cut first.

**`pydef("src/aython/codegen.py", "generate")`** finds the definition with `ast`: a top-level name, or a dotted path for a method or nested function (`"Frame.__init__"`). Decorators are included.

**`python_output("tests/mvp/pass_fn_fib.py")`** runs the program under the CPython running the build (`sys.executable`) the way the judge's oracle does: the judge's shim for `read_file`/`write_file`/`append_file`/`argv`, its package driver for relative imports, and the file's `# mvp-argv:` arguments. It runs in a temporary copy of `tests/mvp/`, so programs that write files do not touch the repository. The final newline is dropped. For a `pass` program the judge requires the ELF's stdout to be byte-identical, so this is also what the ELF prints; say so on the page, and do not claim the ELF was run. A non-zero exit fails the build unless `allow_error=True`. Only programs under `tests/mvp/` are accepted. Put it in a fence:

````markdown
```text
[[ python_output("tests/mvp/pass_fn_fib.py") ]]
```
````

Example of a section built from helpers:

```markdown
The call site passes the argument in `rdi` and the count in `r10d`:

[[ emit("tests/mvp/pass_fn_fib.py", label="main_main", around="call fn_fib", context=3) ]]

and `int_add` boxes the sum with `int_new`:

[[ runtime("int_add", around="int_new|jo ", context=2) ]]
```

## Build-time data (`figures/`)

Every module in `docsite/figures/` (except names starting with `_`) is imported by the build, in name order. Each defines:

```python
PUBLISH = True   # optional: also write the result to <out>/data/<module>.json for widgets

def collect(ctx) -> dict:
    """..."""
```

`ctx` is a `docsite.figures.Context` with `ctx.repo` (the build's `sources.Repo`: `read(path)`, `file(path, lines)`, `runtime_text()`, `runtime_symbols()`, `runtime_excerpt(symbol)`, `emitted(path)`, `python_def(path, qualname)`, `python_stdout(path)`), `ctx.root` (the repository root `Path`) and `ctx.inline(markdown) -> html`. The result must be a non-empty dict of JSON-serialisable values; it becomes `data.<module>` in every page. Parse real repository files and raise `docsite.sources.SourceError` when a parse finds nothing, so a changed file layout stops the build instead of leaving a page with holes. Modules do not read each other's results; shared reading code belongs in `sources.py`. A new module needs no registration.

The modules that exist:

| Module | Reads | Keys |
|---|---|---|
| `corpus` | `tests/mvp/*.py`, `tests/mvp/inc_dotpkg/*.py`, with the judge's own `parse_expectation` | `total`, `programs` (not `skip`), `counts.{pass,error,abort,reject,skip}`, `details.{error,abort,reject}` (detail -> count, e.g. `details.error.TypeError`), `files` (each `path`, `name`, `kind`, `detail`, `argv`, `lines`, `marked`), `unmarked` |
| `runtime` | `runtime.s` | `lines`, `comment_lines`, `blank_lines`, `symbols` (`.globl` names in file order), `symbol_count`, `path` |
| `census` | `docs/stdlib-census.md`, and `--min-accepted` in `.github/workflows/ci.yml` | `baseline` (`label`, `accepted`, `total`, `percent`), `entries` (oldest first: `date`, `title`, `delta`, `floor_from`, `floor`, `accepted`, `total`, `percent`), `latest`, `ci_floor`, `total_files` |
| `bench` | `bench/results/*.md`, `bench/programs/*.py` | `machines` (each `machine`, `file`, `rounds`, `rows`: `program`, `elf_s`, `py_s`, `ratio`, `elf_rounds`, `py_rounds`), `by_program` (first machine, by file name), `programs`, `unrecorded` (programs with no recorded row) |
| `examples` | the Assembly reader's programs, run through the real frontend and codegen with `_spans.py` | `examples` (each `name`, `path`, `title`, `note`, `files` (`path`, highlighted `lines`, `imports`), `asm` (highlighted lines), `owner` (statement index per assembly line, -1 for none), `stmts` (`f`, `a`, `b`, `h`, `anc`), `labels`, `edges` (`[line, kind, target]`), `featured`, `used`), `helpers` (by name: `first`, `last`, highlighted `lines`); read by `widgets/reader.js` |
| `subset` | `src/aython/frontend.py` run over the corpus | `refusals` (per reject program: `name`, `path`, `wanted`, `message`, `feature`, `stage`, `function`, `line`, `category`, `source`), `counts`, `categories`, `stages`, `tables` (the frontend's constants), `compiled`, `merged`, `mro`; read by `widgets/refusals.js` |
| `emitter` | `src/aython/codegen.py` and its output for chosen corpus statements (not published) | `constants` (incl. `own`: each `OWN_*` with `used_by`), `frames`, `stmt[program][line]` (`html`, `own_html`, optional `skeleton_html`, `text`, `lines`, `source`), `walks[name]` (`code`, `at`) |

The chapter modules below serve one chapter each; their keys are listed in each module's docstring.

| Module | What it holds | Published as JSON |
|---|---|---|
| `census_log` | The parts of the stdlib census log that `census` does not read | no |
| `judgeci` | The CI pipeline and the fuzzer's CI runs, for the judge chapter | no |
| `judgecorpus` | The whole corpus with what each side says, for the corpus browser (`widgets/corpus.js`) | yes |
| `limits` | Every recorded place where an aython program behaves differently from CPython, for the limits chapter | no |
| `machine` | Codegen's frame rules and real call sequences traced through the stack (`widgets/callframe.js`) | yes |
| `objects` | Object layouts, type tags, immortals, the allocator, and replayed refcounts (`widgets/layout.js`, `widgets/refcount.js`) | yes |
| `overview` | Command lines read from the Typer apps, the subset's vocabulary, CI's fixed counts, every page's heading ids, and the figures `README.md` quotes (the build fails when one is stale) | no |
| `parser` | `parser/*.s`, its Python references, and the CI checks that tie them together | no |
| `runtime_tour` | The runtime chapter's numbers and cut points, read out of `runtime.s` (`widgets/dict.js`, `widgets/floatbits.js`) | yes |
| `speed` | What each benchmark program stresses and what each recorded optimisation moved (`widgets/bench.js`) | yes |
| `tokens` | Token streams and syntax trees for a few corpus programs, from the self-hosted track's Python references (`widgets/tokens.js`) | yes |

Examples: `[[ data.census.latest.accepted ]]/[[ data.census.latest.total ]]`, `[[ data.bench.by_program["fib30.py"].ratio ]]x`, `[[ data.runtime.symbol_count ]]`, `[% for kind, n in data.corpus.counts.items() %]...[% endfor %]`. Bench figures are wall-clock seconds recorded on native x86-64 hardware (`machines[i].machine` names it); they are the only timings a page may quote.

## Widgets

A widget is an interactive figure: `static/widgets/<name>.js`, an ES module, mounted into an element with `data-widget="<name>"`:

```html
<figure class="widget">
<div data-widget="bytes" data-kind="int"></div>
<figcaption>One sentence saying what the figure shows and what to try.</figcaption>
</figure>
```

Write the `<figure>` block with no blank lines inside it; a blank line ends a raw HTML block in Markdown. The caption becomes "Figure N."; a widget without a `<figure>` and caption (such as a quiz) is fine.

### The module contract

```js
// Header comment, required: what the figure shows; which repository code its
// rules come from (file and symbol, e.g. runtime.s int_new, src/aython/codegen.py
// _emit_call); and that it must change when that code changes. Then the data it
// reads, its data-* attributes and JSON configuration, and its keyboard controls.

import { h, button, loadData } from "./util.js";

export const css = `.bx-row { ... }`;            // optional; added to the page once

export default async function mount(el, config) {
  // el: the <div data-widget>, emptied, with class "w" (the card style).
  // el.dataset: its data-* attributes.  config: parsed JSON from a
  // <script type="application/json"> child of el, or {} when there is none.
}
```

`static/site.js` imports `./widgets/<name>.js` relative to itself, so modules load under `/aython/` and locally. A module that throws shows "This figure could not be loaded." in place and logs the error to the console. Prefix a widget's CSS classes with a short tag of its own (`bx-`) so they cannot collide.

A widget that simulates runtime behaviour reproduces the real algorithm as `runtime.s` or `codegen.py` implements it (read the assembly), not a textbook version, and its header comment names the symbols it follows. Data that comes from the repository comes from a `figures/` module with `PUBLISH = True`, read with `loadData("<module>")`; never paste repository numbers into a widget.

### `util.js`

| Export | Use |
|---|---|
| `h(tag, attrs, ...children)` | Make an element. `attrs`: `class`, `text`, `html`, `on<event>` handlers, other attributes; `null`/`false` children and attributes are skipped |
| `s(tag, attrs, ...children)` | The same for SVG elements |
| `loadData(name)` | Fetch `data/<name>.json` (relative to the site root, cache-busted) |
| `button(label, onClick, cls)` | A `.w-btn` button; `cls` `"primary"` for the main action |
| `seg(options, value, onChange)` | Segmented control; `options` `[{value, label}]`; returned element has `.set(v)` |
| `range({label, min, max, step, value, format, onInput})` | Labelled slider showing its value; `.set(v)` |
| `stat(label, kind)` | A number with a caption for a `.w-readout` row; `kind` `""`, `"accent"`, `"py"`, `"good"`, `"bad"`; `.set(text)` |
| `onTheme(callback)` | Called after the reader switches light/dark, for figures that draw with colours read from CSS |
| `cssColor("--accent")` | A colour token's current value |
| `reducedMotion` | True when the reader asked for reduced motion: skip animations |
| `uid(prefix)` | A page-unique id for `aria-*` references |
| `rng(seed)` | Seeded random generator, so a figure shows the same draw on every load |
| `fmtN(n)`, `fmtX(x)`, `fmtS(s)`, `fmtNs(ns)` | `1,048,576`; `0.68x`; `0.076 s`; `12.3 µs` |
| `scale([d0, d1], [r0, r1], log)` | Linear (or log) map from data to pixels |

### `widgets.css` classes

`.w-controls` (a row of controls; `.bottom` under the stage), `.w-label`, `.w-spacer`, `.w-btn` (`.primary`), `.w-seg`, `.w-range`, `.w-select`, `.w-stage` (the drawing; scrolls sideways itself if it must), `.w-readout` with `.w-stat`, `.w-note`, `.w-verdict` (`.good`, `.bad`, `.accent`), `.cells` and `.cell` (a row of boxes: memory words, list slots; colour classes `.accent`, `.py`, `.good`, `.bad`, `.dim`, `.ghost`, `.done`, size `.small`), `.w-legend` with `<i class="accent">`, `.w-code` with `.w-code-line` (`.on` highlights a line; give the container class `code` too for syntax colours), `.w-static` (fallback content).

### Colours and theming

Use only the CSS variables, never literal colours, so a widget follows the light/dark switch:

| Variable | Meaning |
|---|---|
| `--bg`, `--bg-raised`, `--panel` | Page background, card background, a recessed panel |
| `--ink`, `--ink-soft`, `--muted` | Text: main, secondary, captions |
| `--rule`, `--rule-strong` | Hairlines and borders |
| `--accent`, `--accent-soft` | aython: the thing being shown (the ELF, generated code, the runtime) |
| `--py`, `--py-soft` | CPython: what aython is compared against |
| `--alt`, `--alt-soft` | A third, neutral series |
| `--good`, `--good-soft`, `--bad`, `--bad-soft` | Right/wrong, pass/fail |
| `--code-bg` | Code background |
| `--sans`, `--serif`, `--mono` | Fonts |
| `--measure`, `--wide` | Text column width, widest a figure may be |

The theme is `data-theme="light|dark"` on `<html>`. CSS reading the variables needs nothing more; JavaScript that copies a colour into SVG attributes redraws in `onTheme(...)`.

### Accessibility and layout

- Every control is a native `button`, `input` or `select`, reachable with Tab and usable with Enter/Space; arrow keys where they make sense (a stepper: left/right). Say the keys in the header comment.
- Text that changes in response to the reader (a verdict, a step's note) is in an element with `aria-live="polite"`.
- At phone width (375 px) the page must not scroll sideways: wrap controls (`.w-controls` already wraps), stack columns under 40rem, and let only a wide drawing scroll inside `.w-stage`.
- Respect `reducedMotion`.

### Quiz (`quiz.js`)

Each report chapter ends with a "Check yourself" quiz of 3-5 questions. Write it with the `quiz` helper; question text, choices and explanations are Markdown (code spans, emphasis, `/` and `repo:` links):

```markdown
## Check yourself

[[ quiz([
  {"q": "What does `int_add` return when both operands are ints?",
   "choices": ["A borrowed reference to one operand", "A new owned int, refcount 1", "Nothing; the result is in `rbx`"],
   "answer": 1,
   "explain": "Every helper borrows its inputs and returns a **new owned** reference; `int_new` sets the refcount to 1."},
  {"q": "Which register carries the first argument into a helper?",
   "choices": ["`rax`", "`rdi`", "`rsp`"],
   "answer": 1,
   "explain": "System V AMD64 passes integer and pointer arguments in `rdi`, `rsi`, `rdx`, `rcx`, `r8`, `r9`."},
]) ]]
```

`answer` is the index of the right choice, from 0. Each question needs `q`, at least two `choices` and `answer`; `explain` is optional. A malformed question fails the build. The reader picks a choice (a button); the right one is marked, the explanation shown and announced, and a wrong answer offers "Try again". Without JavaScript the questions show as a list with the answers folded away. The helper puts the questions in a `<script type="application/json">` child, `{"title": ..., "questions": [{"q", "choices", "answer", "explain"}]}` with the text already as HTML; a single plain-text question can also be written by hand as `<div data-widget="quiz" data-q="..." data-choices="a|b|c" data-answer="1" data-explain="..."></div>`.

### Stepper (`stepper.js`)

A generic step-through: an optional listing on the left, an optional table of named values on the right, and a note per step. Each step highlights some listing lines and sets the values; values that changed since the previous step are marked. Previous/Next buttons, left/right arrows, Home/End.

```markdown
[[ stepper(
  code=emit_text("tests/mvp/pass_fn_fib.py", label="main_main"),
  state_title="Registers",
  steps=[
    {"label": "prologue", "note": "`push rbp` saves the caller's frame base.", "lines": [6], "state": {"rbp": "caller's frame", "rsp": "S - 8"}},
    {"note": "`mov rbp, rsp` makes this frame's base.", "lines": [7], "state": {"rbp": "S - 8", "rsp": "S - 8"}},
    {"note": "`sub rsp, ...` reserves every slot at once.", "lines": "8", "state": {"rbp": "S - 8", "rsp": "S - 8 - frame"}},
  ]) ]]
```

Step keys: `note` (Markdown, required), `label` (short Markdown shown beside the position), `lines` (1-based line numbers of `code`: a list, or `"a-b"`), `state` (name -> value, shown as text). `code` is plain text, usually from `emit_text` or `runtime_text` so it is the real code; line numbers count from the first line of that text. A line number outside `code` fails the build. Because the states are the page author's reading of the code, the page must keep them true when the code changes; prefer a `label=` or `around=` cut that is stable.

### The Assembly reader (`reader.js`)

The `reader` page mounts `<div data-widget="reader" data-repo="...">`, which reads `data/examples.json` from `figures/examples.py`. The programs, their notes and the helpers opened first are listed in `READER_EXAMPLES` there; a featured helper that `runtime.s` no longer exports, or that the program no longer calls, fails the build.

Which statement emitted which assembly line comes from `figures/_spans.py` (a private module, not a figure). For one run it wraps `codegen._emit_stmt`, `_emit_function`, `_emit_def_defaults` and `_emit_class_defaults` so each returns its real lines between two marker lines, and wraps `frontend.parse_source` to remember each statement's file; it then strips the markers and fails the build unless the result is byte-identical to `Repo.emitted`. `figures/emitter.py` uses the same spans to cut one statement's assembly for the report (`data.emitter.stmt`). If codegen stops routing statements through those four functions, the mapping degrades (lines owned by no statement) but can never show wrong code.

## Deployment

`.github/workflows/pages.yml` runs `uv run docsite build --out build/site` on every push to `main` and publishes `build/site` to GitHub Pages; CI (`.github/workflows/ci.yml`) runs the same build on every push and pull request. Every URL in a page is relative, so the output works under `https://sofeikov.github.io/aython/` and at a local server's root; only `404.html` uses `base` from `site.toml`.
