<p class="lede">The corpus in <code>tests/mvp/</code> was written for the subset, so it can only show that the subset works on programs shaped for it. The stdlib census asks a harder question: of the Python files CPython itself ships, written by people who never heard of aython, how many does the frontend accept as they are? The answer is small, and the way it moves, slice by slice, says more about the subset than any count of supported features.</p>

The latest recorded figure is **[[ data.census.latest.accepted ]] of [[ data.census.latest.total ]] files ([[ data.census.latest.percent ]]%)**, up from [[ data.census.baseline.accepted ]] ([[ data.census.baseline.percent ]]%) at the first measurement. CI fails any change that takes the count below [[ data.census.ci_floor ]].

## What is measured

`aython stdlib-census` walks a directory of Python files, by default the running interpreter's own standard library, and asks the frontend about each one. The whole classification is one function:

[[ pydef("src/aython/stdlib.py", "census_file") ]]

Three things about it decide what the numbers mean.

**Accepted means compiled, nothing more.** A file is accepted when `compile_source` returns without raising: it parses, every construct is inside the subset, and every import it makes can be resolved and is itself inside the subset. Nothing is assembled, nothing runs, and no output is compared with CPython. The census is a measure of *reach*, not of correctness; correctness is [the judge's](/report/judge/) job, on the corpus.

**Each refused file votes once, for its first wall.** The frontend stops at the first construct it refuses (see [From source to a checked program](/report/frontend/)), and `feature_of` keeps the text after `unsupported:` in that message:

[[ pydef("src/aython/stdlib.py", "feature_of") ]]

So the histogram the command prints counts *first* blockers. A file that uses `import`, default arguments and classes is counted once, under whichever the frontend meets first. Deeper walls stay invisible until the shallow ones fall, which is why a slice can remove a whole category from the histogram without accepting a single new file.

**Imports must close.** `census_file` passes the file's real path, and the frontend resolves `import m` against the importing file's own directory (`_expand_imports` in [`frontend.py`](repo:src/aython/frontend.py)). An importing file is accepted only if every module it pulls in is found there and is itself accepted. Most of the standard library imports `sys`, `os` or a C extension such as `_abc`, none of which exists as a sibling `.py` file, so imports are a wall that subset work alone cannot remove.

```mermaid What the census does with each file. Nothing after the frontend runs: no assembler, no executable, no CPython oracle.
flowchart LR
  f["one stdlib .py file"] --> cs["compile_source(source, path)"]
  cs -->|"returns"| acc["accepted"]
  cs -->|"FrontendError"| fb["feature_of: text after unsupported:"] --> hist["first-blocker histogram"]
  cs -->|"imports"| sib["sibling .py files, compiled the same way"] --> cs
  class cs accent
  class acc good
```

## Which tree, which CPython

The default root is `sysconfig.get_path("stdlib")`, the standard library of whatever CPython runs the command (`default_stdlib` in [`stdlib.py`](repo:src/aython/stdlib.py)), and the report names that version on its first line. The recorded figures are for CPython [[ data.census_log.method_python ]], whose tree the log describes as [[ data.census_log.method_files ]] files.

Numbers compare only within one version, because each CPython release adds, removes and rewrites files. They also compare only within one *tree*: the census counts every `*.py` file under the root, recursively, so an installation that keeps its test suite or third-party packages under the same directory measures a different and much larger tree with the same version number. A count from another machine is a different measurement, not a regression.

`--stdlib DIR` measures any other directory, and `--out FILE` writes the Markdown report (default `build/stdlib-census.md`, which is not committed):

```bash
uv run aython stdlib-census                         # this CPython's stdlib, report in build/
uv run aython stdlib-census --stdlib path/to/Lib    # another tree
uv run aython stdlib-census --min-accepted [[ data.census.ci_floor ]]      # what CI runs: fail below the floor
```

## The floor in CI, and why a floor

The census runs on every push and pull request, as one step of [`.github/workflows/ci.yml`](repo:.github/workflows/ci.yml), which runs the command with `--min-accepted [[ data.census.ci_floor ]]`. The command exits non-zero when fewer files than that are accepted:

[[ pydef("src/aython/cli.py", "stdlib_census") ]]

It is a floor, not an exact count, on purpose:

| Alternative | What would go wrong |
|---|---|
| No check at all | A change that tightens a refusal, or breaks import resolution, could quietly un-accept stdlib files; the corpus would not notice, because its programs are shaped for the subset |
| An exact count | The test would fail whenever the runner's CPython is updated and its tree changes by a file, which says nothing about aython |
| A floor | Fails only on a loss; a slice that raises the count raises the floor in the same pull request, so the gain cannot later be lost unnoticed |

The floor is a ratchet: it only moves up, and only by hand, in the change that earned it. It says nothing about *which* files are accepted. If one file were lost and another gained in the same change, the count, and so the check, would not move.

## The numbers, slice by slice

`docs/stdlib-census.md` is the durable record: one entry per slice that changed the subset, with the count after it. The figure is drawn from that log at build time; the site's build does not run the census.

<figure class="widget">
<div data-widget="census"></div>
<figcaption>Files of the CPython [[ data.census_log.method_python ]] standard library the frontend accepts, after each slice in the census log, with the CI floor. Point at a slice, or tab to the chart and use the arrow keys, to read what it changed. Switch to "Only slices that moved it" to see the [[ data.census.entries|selectattr("delta", "gt", 0)|list|length ]] that raised the count.</figcaption>
</figure>

| Logged | Slice | Change | Accepted | CI floor |
|---|---|---|---|---|
| | Baseline ([[ data.census.baseline.label ]]) | | [[ data.census.baseline.accepted ]]/[[ data.census.baseline.total ]] ([[ data.census.baseline.percent ]]%) | |
[% for e in data.census.entries %]
| [[ e.date ]] | [[ e.title ]] | [% if e.delta > 0 %]**+[[ e.delta ]]**[% else %]+0[% endif %] | [[ e.accepted ]]/[[ e.total ]] ([[ e.percent ]]%) | [[ e.floor ]] |
[% endfor %]

## What moved it, and what did not

At the baseline, the first walls were these (the log's table, the files whose first refusal was each construct):

| First blocker at the baseline | Files |
|---|---|
[% for row in data.census_log.blockers %]
| [[ row.html ]] | [[ row.files ]] |
[% endfor %]

Of the [[ data.census.entries|length ]] slices logged since, [[ data.census.entries|selectattr("delta", "gt", 0)|list|length ]] raised the count and [[ data.census.entries|selectattr("delta", "eq", 0)|list|length ]] left it where it was.

**The slices that raised it:** [% for e in data.census.entries if e.delta > 0 %][[ e.title ]] (+[[ e.delta ]])[% if not loop.last %]; [% endif %][% endfor %].

Three patterns are visible in the log.

**The cheap, shallow slices came first and paid at once.** Skipping docstrings removed the commonest first wall outright, because a module's docstring is usually its first statement: a small change to the frontend, and every file whose *only* problem was its docstring was accepted. Ignoring annotations did the same on a smaller scale.

**The later gains are single files with nothing else in the way.** The files that each later slice accepted are small modules of constants, simple functions and plain classes: the log names `xml/dom/NodeFilter.py` for `NotImplementedError` as a raise kind, `tkinter/constants.py` for multi-target assignment, `xml/sax/handler.py` for `raise Name`, and `curses/ascii.py` for chained comparisons. A file joins the count only when its *last* wall falls, and for most of the library that last wall is an import of a module with no `.py` source.

**The slices that held the count still moved the wall.** Flexible signatures changed the calling convention (defaults, `*args`, keyword-only parameters, `**kwargs`) and accepted no new file: the log records that the files they freed piled up behind `import`, which became the top wall. Imports then accepted few files, because of the closure rule above, and turned the histogram into a list of missing C-extension and platform modules. Classes, inheritance, `try`-`else` and slice stores each dissolved a small wall into the next one. That is the census working as intended: the log's Method section says that re-running it after each slice "shows the wall moving, which is the point".

::: note The order of the slices
The log's own reading of the first measurement was a roadmap: docstring skipping and annotation ignoring are near-zero-risk, defaults are contained frame-table work, `*args` and keyword arguments touch the calling convention, and `import` is the first big slice. Each later entry names the next wall its re-scan exposed.
:::

## What the census does not say

- **That accepted files run correctly.** Nothing is executed. An accepted file may abort at run time, or print something CPython would not, wherever the subset's semantics differ (see [Where it differs from CPython](/report/limits/)).
- **How useful the subset is.** The standard library is a hard target by design: it is written against the full language and leans on C extensions. A low percentage is the expected result, and the trend is the signal.
- **Anything about deeper walls.** The histogram ranks first blockers only. A wall can only be seen once every wall in front of it is gone.
- **Today's exact figure on your machine.** The build quotes the last logged entry. Run the command for a current count, and compare it only with counts from the same tree.

## Where this lives

| Concept | Where |
|---|---|
| Classifying one file | [`src/aython/stdlib.py`](repo:src/aython/stdlib.py) `census_file`, `feature_of` |
| Walking a tree, the report | [`src/aython/stdlib.py`](repo:src/aython/stdlib.py) `census_dir`, `render_markdown`, `default_stdlib` |
| The command and the floor | [`src/aython/cli.py`](repo:src/aython/cli.py) `stdlib_census` (`aython stdlib-census`, `--min-accepted`) |
| What "accepted" runs | [`src/aython/frontend.py`](repo:src/aython/frontend.py) `compile_source`, `_expand_imports`, `FrontendError` |
| The floor CI enforces | [`.github/workflows/ci.yml`](repo:.github/workflows/ci.yml), the `stdlib-census --min-accepted` step |
| The log of slices | [`docs/stdlib-census.md`](repo:docs/stdlib-census.md) |
| This page's data | [`docsite/figures/census.py`](repo:docsite/figures/census.py), [`docsite/figures/census_log.py`](repo:docsite/figures/census_log.py) |

## Check yourself

[[ quiz([
  {"q": "The census marks a stdlib file as accepted. What has been checked about it?",
   "choices": ["It compiles, runs and prints what CPython prints", "The frontend's `compile_source` raised nothing for it and for every module it imports", "It parses with `ast`", "It assembles and links with `runtime.s`"],
   "answer": 1,
   "explain": "`census_file` calls `compile_source` and counts the file as accepted when no `FrontendError` comes out. Nothing is assembled or run, and no output is compared."},
  {"q": "A file uses default arguments on line 10 and `import sys` on line 2. Which blocker does it count under?",
   "choices": ["Both", "Default arguments, the more common one", "Whichever the frontend refuses first; here the import, which it meets first", "Neither: files with two blockers are skipped"],
   "answer": 2,
   "explain": "Each refused file votes once, for the construct named in the first `FrontendError`. Imports are expanded before the rest is checked, so a missing `sys` refuses the file before line 10 is looked at."},
  {"q": "A slice adds a construct that 40 stdlib files use, and the accepted count does not change. What is the likeliest reading?",
   "choices": ["The slice is broken", "Those files had other, deeper walls behind this one; the histogram should show them moving to their next blocker", "The census only counts files without imports", "CI's floor stopped the count from rising"],
   "answer": 1,
   "explain": "A file joins the count only when its last wall falls. The log is full of +0 slices that moved files from one first blocker to the next, such as flexible signatures piling files onto the `import` wall."},
  {"q": "Why does CI check a floor (`--min-accepted N`) rather than the exact count?",
   "choices": ["Exact counts are slow to compute", "A floor fails only on a loss, survives the runner's stdlib changing under it, and is raised by hand when a slice earns more", "The count is random", "The census cannot report an exact count"],
   "answer": 1,
   "explain": "The floor is a ratchet against regressions. An exact count would fail on unrelated changes to the CPython tree; no check at all would let a tightened refusal un-accept files silently."},
]) ]]
