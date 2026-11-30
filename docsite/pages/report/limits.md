<p class="lede">aython is held to printing exactly what CPython prints, but only inside its subset, and even there not everywhere. Each difference was chosen: most because matching CPython would have needed a big integer type, a Unicode string type, class objects or a cycle collector, and the rest because CPython itself gives no single answer to match. This chapter lists every difference the repository records: what CPython does, what aython does, why, and which corpus file pins it down, or why no file can.</p>

There are three ways an aython program can behave differently from CPython, and the repository treats them differently.

| Kind of difference | What happens | How the repository pins it |
|---|---|---|
| **Refused** | The frontend stops with `aython: unsupported: ...` before anything is built | A `reject:` file; the program never runs, so nothing can differ at run time. The [frontend chapter]([[ root ]]report/frontend/) covers these |
| **Aborts where CPython does not** | The ELF prints one `aython: <Kind>` line and exits 1; CPython prints a result, or fails differently | An `abort:<Kind>` file: the judge pins the ELF side and ignores CPython ([how]([[ root ]]report/judge/#turning-a-divergence-into-a-test)) |
| **Runs, but differently** | Both run to completion and print different text | Usually nothing can: a `pass` file needs identical bytes. These are recorded in the docs and kept out of the corpus and the fuzzer |

```mermaid Which marker, if any, can pin a difference. Only one of the five outcomes on the right is an ordinary test; the rest are how the corpus records, or cannot record, a divergence.
flowchart TD
  q1{"Does the frontend<br/>accept the program?"} -->|no| rej["reject: file<br/>nothing runs"]
  q1 -->|yes| q2{"Does the ELF fail?"}
  q2 -->|yes| q3{"Does CPython fail<br/>naming the same kind?"}
  q3 -->|yes| err["error: file<br/>both fail alike"]
  q3 -->|no| ab["abort: file<br/>CPython's result ignored"]
  q2 -->|no| q4{"Does CPython fail?"}
  q4 -->|yes| none1["no marker fits<br/>recorded in the docs"]
  q4 -->|no| q5{"Same stdout bytes?"}
  q5 -->|yes| pass["pass file<br/>no difference"]
  q5 -->|no| none2["no marker fits<br/>recorded in the docs"]
  class ab accent
  class err,pass good
  class none1,none2 bad
```

The list below has [[ data.limits.counts.total ]] entries: [[ data.limits.counts.pinned ]] pinned by a corpus file and [[ data.limits.counts.unpinned ]] recorded in the docs or the code with no file that could hold them. The build checks every named file: it must exist and carry exactly the marker shown, or the site does not build. Where a file pins the case, the CPython column is not written by hand: it is what CPython [[ data.judgecorpus.python ]] printed for that file when this page was built.

[% macro pycell(row) -%]
[%- if row.probe and row.kind != "boundary" -%]
[%- set f = data.judgecorpus.files | selectattr("name", "equalto", row.probe) | first -%]
[%- if f.py.rc == 0 -%]
[%- set lines = f.py.out.strip().splitlines() -%]
[%- if lines -%]
Prints `[[ (lines[0][:60] ~ ("…" if lines[0] | length > 60 else "")) | replace("|", "\\|") ]]` and exits 0
[%- else -%]
Runs to exit 0, printing nothing
[%- endif -%]
[%- else -%]
`[[ f.py.err[:80] | replace("|", "\\|") ]]`, exit [[ f.py.rc ]]
[%- endif -%]
[%- else -%]
[[ row.cpython ]]
[%- endif -%]
[%- endmacro %]
[% macro pinned(row) -%]
[%- if row.probe -%]
[`[[ row.probe ]]`](repo:tests/mvp/[[ row.probe ]]) `[[ row.marker ]]`
[%- else -%]
None. [[ row.unpinned ]]
[%- endif -%]
[%- endmacro %]
[% macro table(category) -%]
| Case | aython | CPython | Why | Pinned by |
|---|---|---|---|---|
[% for row in data.limits.rows if row.category == category -%]
| [[ row.what ]] | [[ row.aython ]] | [[ pycell(row) ]] | [[ row.why ]] | [[ pinned(row) ]] |
[% endfor %]
[%- endmacro %]

## Integers are 64-bit

An aython int is a 24-byte box: refcount, type pointer, and one signed 64-bit payload (the [objects chapter]([[ root ]]report/objects/) draws it). CPython's int grows as large as memory allows. Arbitrary precision would need its own variable-length object, its own allocator and its own arithmetic in assembly, and the subset was designed without it ([docs/core-design.md](repo:docs/core-design.md), "Int width" in the decisions table). The rule instead is that a result which does not fit is never silently wrong: every arithmetic helper checks, and aborts `OverflowError`.

[[ runtime("int_mul", around="imul|jo abort_overflow", context=2) ]]

`imul` sets the processor's overflow flag when the signed product does not fit in 64 bits, and `jo` jumps on it. `int_add` and `int_sub` test the flag the same way; `int_neg` compares against `INT64_MIN` before negating, the one value whose negation does not fit; and `int_shl` shifts the result back with `sar` and requires the original value.

[[ table("ints") ]]

The abort is an ordinary unwind, so a `try`/`except OverflowError` around `2**62 * 4` catches it in aython. In CPython the same handler never runs, because nothing is raised. The fuzzer keeps every generated literal small for this reason, and classifies an ELF-only `OverflowError` as the one known divergence rather than a failure.

## Strings are ASCII bytes

A str is a length and a pointer to bytes, and its length is both its byte count and its character count. That one equation makes indexing, slicing, `len` and hashing simple byte operations, and it only holds if every character is one byte. So non-ASCII text is kept out at every door: string literals are refused by the frontend, `read_file` and `argv()` abort `ValueError` on any byte of 128 or above, and `chr` stops at 127.

[[ runtime("chr_new", around="issue #81|0x10FFFF|abort_overflow|abort_value", context=1) ]]

[[ table("strings") ]]

`"a" % "b"` is an odd entry: CPython raises `TypeError` for that particular pair as well (the table shows what it printed). The probe pins aython's rule, that every `%` on a str aborts, which also covers `"%d" % 1`, where CPython prints `1`.

## Instances are plain dicts

A class instance is a dict whose keys are its attribute names, with no class pointer anywhere. Methods are resolved at compile time to flattened functions such as `C__get`, so nothing at run time needs to know an object's class ([the frontend chapter]([[ root ]]report/frontend/) explains the flattening). That keeps the runtime's object kinds fixed, and it is why anything that needs to know the class at run time differs: printing an instance, comparing two instances, and failing to find an attribute. A missing attribute is a dict lookup that misses:

[[ emit("tests/mvp/abort_class_missing.py", label="main_main", around="attr key|call str_new|call obj_getitem", context=1) ]]

[[ table("instances") ]]

## Errors are a kind, not an object

When something fails, the runtime does not build an exception object. It jumps to one of eleven stubs, each of which loads a kind id into `eax` and enters the unwinder; if no handler is waiting, the kind's name is written to stderr and the process exits with status 1.

| Stub | Kind id | Kind |
|---|---|---|
[% for k in data.limits.kinds -%]
| `[[ k.stub ]]` | [[ k.id ]] | `[[ k.kind ]]` |
[% endfor %]

[[ runtime("abort_msg") ]]

There is no traceback, no message, and no kind outside these [[ data.limits.kinds | length ]]: no `AttributeError`, no `NameError`, no `SystemExit`. Wherever CPython would raise one of those, aython either refuses the program at compile time or aborts with the nearest kind it has. The judge was built around this: it compares only whether both sides failed and whether both stderrs name the kind ([the judge chapter]([[ root ]]report/judge/#five-kinds-of-expectation)).

[[ table("errors") ]]

## Memory, depth and recursion

All memory is one [[ data.judgeci.judge.arena_mib ]] MiB arena mapped at start-up. Object headers are recycled through free lists, while item, byte and entry buffers are never returned. Objects are freed by reference counting alone, with no cycle collector, and the printer and equality walk nested containers by plain recursion with a fixed depth cap:

[[ runtime("obj_eq", around="eq_depth|cmp rax, 100|abort_recursion", context=1) ]]

The cap is a depth, not cycle detection. A self-referential list hits it and aborts instead of overflowing the native stack, which is the point; but an acyclic list nested 101 deep hits it too. `repr` is different: it keeps a stack of the containers it is inside and spells a cycle as `[...]`, exactly like CPython, so only `print` and comparison are cut off by the cap.

[[ table("memory") ]]

## Hashes and order

Sets are the one type whose output order depends on hash values. aython's set is a transliteration of CPython's own table, so for ints, floats, bools and tuples, whose hashes it reproduces exactly, a set prints and iterates in CPython's order through every resize. Strings are the exception, on purpose: CPython seeds its string hash per process, so the order of a set of strings changes from one run of CPython to the next. aython hashes strings with FNV-1a, with no seed:

[[ asmfile("runtime.s", lines=data.limits.lines.obj_hash_str) ]]

`None` has a fixed hash in aython, the value CPython gave its own `None` on one build; CPython hashes the object's address, which can vary:

[[ asmfile("runtime.s", lines=data.limits.lines.obj_hash_none) ]]

[[ table("hashing") ]]

None of these can be a corpus case: there is no single CPython answer to compare against. The corpus and the fuzzer therefore never print, iterate or `pop` a set that holds strings; membership, length, equality and mutation are exact and are tested.

## Builtins and operators

The remaining differences come from what the subset leaves out: lazy iterators, view objects, a complex type, slices as values, and the compile-time sharing of constants.

[[ table("builtins") ]]

## What is not on this list

- **Refusals.** Generator expressions, `with`, `lambda`, `int()` and `float()`, `str.format` and the rest of the [[ data.corpus.counts.reject ]] `reject` cases are not differences in behaviour: the program never runs. Only `rej_nonstr.py` is listed above, because the ASCII rule shows up at run time too.
- **Things CPython does not guarantee.** Addresses in `repr`, the order of a set of strings, and which constants are shared are not part of Python's meaning; aython's answers are as valid as CPython's, they just are not the same bytes.
- **Speed.** Timing is a separate question, treated in [the speed chapter]([[ root ]]report/speed/).
- **Unrecorded differences.** This list is everything the repository records. A difference nobody has noticed is not here; the [fuzzer]([[ root ]]report/judge/#the-fuzzer) exists to find those, and each one it finds becomes either a fix or a new `abort:` file.

## Where this lives

| Concept | Where |
|---|---|
| The recorded limits | [README.md](repo:README.md) "Limits"; [docs/core-design.md](repo:docs/core-design.md) Program contract, Non-goals, Later |
| The probes | [tests/mvp/](repo:tests/mvp) `abort_*.py`, `err_io_nonascii.py`, `err_power_value.py`, `err_power_overflow.py` |
| How an `abort` probe is judged | [src/aython/judge.py](repo:src/aython/judge.py) `_check_abort` |
| 64-bit overflow checks | [runtime.s](repo:runtime.s) `int_add`, `int_sub`, `int_mul` (`jo abort_overflow`) |
| ASCII checks | `runtime.s` `chr_new`; `src/aython/frontend.py` (non-ASCII literal refusal) |
| Instances as dicts | `src/aython/codegen.py` attribute reads through `obj_getitem` |
| Kinds and the abort path | `runtime.s` `abort_msg`, `abort_type` ... `abort_notimpl`, `exc_check` |
| Depth caps | `runtime.s` `obj_eq` (`eq_depth`), `aython_print_obj` (`print_depth`) |
| Hashes | `runtime.s` `obj_hash` (`obj_hash_str`, `obj_hash_none`), `obj_hash_float` |
| The fuzzer's avoidance rules | [src/aython/fuzz.py](repo:src/aython/fuzz.py) module docstring, `KNOWN_DIVERGENCE`, `compare_runs` |
| This page's table | [docsite/figures/limits.py](repo:docsite/figures/limits.py); CPython's side from [docsite/figures/judgecorpus.py](repo:docsite/figures/judgecorpus.py) |

## Check yourself

[[ quiz([
  {"q": "`x = 2**62 * 4` is the body of a `try` whose handler is `except OverflowError:`, and the handler prints `big`. What do the two sides print?",
   "choices": ["Both print `big`", "aython prints `big`; CPython prints nothing, because nothing is raised", "aython aborts `OverflowError` because aborts cannot be caught"],
   "answer": 1,
   "explain": "An abort is an ordinary unwind with kind 7, so a matching handler catches it. CPython computes the product and never enters the handler."},
  {"q": "Why can the `__slots__` store divergence (issue #72) not be a corpus file?",
   "choices": ["It crashes the frontend", "aython succeeds where CPython fails, and `abort` requires the ELF to fail while `pass` requires CPython to succeed", "The judge does not run class programs"],
   "answer": 1,
   "explain": "No marker describes 'ELF exits 0, CPython raises'. `error` needs both to fail, `abort` needs the ELF to fail, `pass` needs both to succeed with the same bytes."},
  {"q": "Why does aython hash strings with FNV-1a instead of CPython's algorithm?",
   "choices": ["FNV-1a is faster on x86-64", "CPython seeds its string hash per process, so there is no fixed order to match; a deterministic hash needs no seed", "CPython also uses FNV-1a"],
   "answer": 1,
   "explain": "Matching CPython exactly would still not match CPython, because CPython changes its own order from run to run. For ints, floats, bools and tuples aython reproduces CPython's hashes and order exactly."},
  {"q": "`c.nope` on an instance with no attribute `nope` aborts `KeyError`, not `AttributeError`. Why?",
   "choices": ["The instance is a dict, the read is a dict lookup with the key `'nope'`, and aython has no `AttributeError` kind", "A bug in `obj_getitem`", "CPython also raises `KeyError` there"],
   "answer": 0,
   "explain": "Attribute reads compile to `obj_getitem` on the instance dict. The eleven kinds have no `AttributeError`, and a missed dict lookup is `KeyError`."},
  {"q": "A program prints a list nested 150 deep, with no cycle. What happens?",
   "choices": ["Both sides print it", "aython aborts `RecursionError` at the print depth cap; CPython prints it", "aython prints `[...]` at depth 100"],
   "answer": 1,
   "explain": "The printer's guard counts depth and aborts past 100. It does not look for cycles; `repr`, which does, would still print the list."},
]) ]]
