<p class="lede">Before any assembly is written, something has to decide whether a program is inside the subset at all. A compiler that guesses at a construct it does not understand produces an executable that prints the wrong thing, and with no person reading the assembly that mistake would go unnoticed. The frontend makes the opposite trade: it reads the program with CPython's own parser, walks every statement and expression, and refuses anything it cannot compile with a message that names the construct. This chapter follows a program through that walk, and through the two rewrites the frontend makes on the way: flattening imports into one module, and flattening classes into functions and dictionaries.</p>

The frontend is one file, [`src/aython/frontend.py`](repo:src/aython/frontend.py). It is ordinary Python that runs on the host machine; nothing in it ends up in the executable. Its output is a checked syntax tree that the [code generator](/report/codegen/) turns into assembly.

## The pipeline

`aython run prog.py` and the judge both build a program the same way, in [`judge.build_program`](repo:src/aython/judge.py): frontend, code generator, then the system assembler and C compiler.

```mermaid From source text to a judged executable. The frontend is the only stage that can refuse a program; everything after it assumes the tree is inside the subset.
flowchart LR
  src["prog.py"] --> parse["parse_source<br/>(CPython ast)"]
  parse --> imports["_expand_imports<br/>(one merged module)"]
  imports --> check["check_program<br/>(subset walk)"]
  check --> gen["codegen.generate"]
  gen --> asm["prog.s.gen"]
  asm --> as1["as"]
  rt["runtime.s"] --> as2["as"]
  as1 --> link["cc ... -lm"]
  as2 --> link
  link --> elf["prog.elf"]
  elf --> judge["judge: same stdout<br/>as python3 prog.py"]
  check -. "aython: unsupported: ..." .-> stop["refused:<br/>nothing assembled"]
  class parse,imports,check,gen accent
  class judge py
  class stop bad
```

The first three boxes are `compile_source`, the frontend's one entry point:

[[ pydef("src/aython/frontend.py", "compile_source") ]]

and the rest is the judge's build step. The generated `prog.s.gen` and the hand-written `runtime.s` are assembled separately and linked by `cc` against libc and the maths library (`-lm`, for `pow`):

[[ pydef("src/aython/judge.py", "build_program") ]]

`compile_source` raises before `codegen.generate` is called, so a refused program never produces a `.s.gen` file, let alone an executable. That is the property the rest of the chapter depends on.

## CPython's parser, not our own

`parse_source` hands the text to `ast.parse`, the parser CPython itself uses. Writing a Python parser was not the problem this part of the project set out to solve: the decision table in [`docs/core-design.md`](repo:docs/core-design.md) puts the frontend on the host, built on `ast`. A parser written in assembly exists as a separate track with its own chapter, [Python without Python](/report/parser/).

Using CPython's parser has a consequence worth noticing: any program that reaches the subset check is already valid Python, because CPython accepted its syntax. The frontend never has to decide what a program *means* in a way CPython would not. It only decides whether it can compile what CPython parsed.

[[ pydef("src/aython/frontend.py", "parse_source") ]]

The one reshaping is for `try: ... else: ...` with no `except`. CPython reports that as a syntax error; the frontend turns that one message into a subset refusal so the corpus can pin it with a `reject:` marker like every other refusal. A real syntax error comes out as `aython: syntax error: ...`, which the judge does not accept as a refusal.

## What the frontend returns

A checked program is three things: the merged tree, the top-level variable names in order of first assignment, and a function table mapping each function to its slot list (parameters first, then the locals it assigns). The code generator gives each name one 8-byte stack slot, in that order. For four corpus programs, this is what `compile_source` returns (computed at build time):

| Program | Top-level variables | Function table |
|---|---|---|
[% for name, c in data.subset.compiled.items() %]
| [`[[ name ]]`](repo:tests/mvp/[[ name ]]) | [% if c.variables %]`[[ c.variables | join("`, `") ]]`[% else %](none)[% endif %] | [% for f, slots in c.funcs.items() %]`[[ f ]]`: `[[ slots | join(", ") ]]`[% if not loop.last %]; [% endif %][% else %](none)[% endfor %] |
[% endfor %]

Three things in that table come from rewrites described below: `Counter____init__` and `Counter__bump` are class methods flattened into ordinary functions; `inc_import_from_helper__x` is a variable of an imported module, renamed into the one merged namespace; and `pass_fn_fib.py` has no top-level variables at all, because `print(fib(10))` assigns nothing.

## Two passes over the tree

`check_program` walks the module twice.

[[ pydef("src/aython/frontend.py", "check_program") ]]

The first pass, `_register_top_defs`, registers every `def` and `class` in the module (including ones nested inside a top-level `if` or `try`) without looking at their bodies. The second pass validates every statement in order. The split exists for forward references: in [`pass_fn_mutual.py`](repo:tests/mvp/pass_fn_mutual.py), `is_even` calls `is_odd` before `is_odd` is defined. A single top-to-bottom pass would refuse that call as unknown; CPython accepts it because the name is only looked up when the call runs.

The tables the walk consults (classes, method owners, the C3 orders) are module globals reset at the start of every `check_program`, so one compilation cannot leak into the next.

### Statements

`check_statement` is a dispatch on the node type. Anything it does not name falls to the last line and is refused with the node's class name:

[[ pydef("src/aython/frontend.py", "check_statement") ]]

That last `else` is why `pass` in a function body, `break`, `continue`, `with`, `global` and `match` are all refused: each arrives as an AST node type the dispatch does not list, and the message says `statement Pass`, `statement Break`, and so on. `assert` and a nested `def` have their own messages. `pass` is admitted in exactly one place, a class body, where `_check_class` skips it.

### Expressions and the order of checking

`check_expr` is the same kind of dispatch for expressions. Most of the subset's rules are one line in it: `if` expressions, `:=`, `*x` and generator expressions are refused by name, and everything else recurses into its operands.

The order in which a statement is checked carries meaning. `_check_assign` checks the right-hand side **before** it records the target name:

[[ pydef("src/aython/frontend.py", "_check_assign") ]]

So `x = x + 1` with no earlier `x` is refused as `use of unassigned name 'x'`, which is CPython's `NameError` moved to compile time. At module level a read must name a variable some earlier statement assigned; inside a function it must name one of the function's own slots. There are no globals and no closures: in [`rej_global.py`](repo:tests/mvp/rej_global.py) a function reads a module-level `x`, and the frontend refuses it with `name 'x' is not assigned in this function (no globals or closures in MVP)`.

::: warning The one hole in "assigned before use"
The check is textual, not flow-sensitive. A name assigned on only one side of an `if` passes the check, and if the other side runs, the read finds the slot's initial value. Codegen starts every slot as `None` (see `_prologue_lines`), so the program prints `None` where CPython raises `NameError`. The docstring of `_prologue_lines` records this as a documented gap.
:::

### Calls, builtins and arity

A call is the most varied expression, and `_check_call` sorts it by what is being called. A user function accepts positional arguments, keywords, `*xs` and `**d`; its arity is checked at run time by the callee, the way CPython does it ([Emitting assembly](/report/codegen/#calls-and-the-calling-convention) shows the `cmp r10d` that does it). A builtin or a method accepts positional arguments only, and the frontend checks its count at compile time against a table. These are the builtins with a range of admitted counts (`print`, `len`, `repr`, `range`, the file builtins, `argv`, `exit` and `isinstance` are checked one by one in `_check_call`):

| Builtin | Arguments admitted |
|---|---|
[% for name, ar in data.subset.tables.builtin_arities.items() %]
| `[[ name ]]` | [% if ar[0] == ar[1] %]exactly [[ ar[0] ]][% else %][[ ar[0] ]] to [[ ar[1] ]][% endif %] |
[% endfor %]

`min([3, 1])` compiles; `min(3, 1)` is refused as `min arity (exactly 1 argument)`, because the runtime's `min_of` takes one iterable. That is a subset choice, not a CPython rule, and the corpus pins it ([`rej_min_multi.py`](repo:tests/mvp/rej_min_multi.py)).

Methods work the same way, through `METHOD_ARITIES`: [[ data.subset.tables.method_count ]] method names on `str`, `list`, `dict` and `set`. The receiver's type is not known at compile time, so the table is keyed by name only. `"s".append(1)` passes the frontend and aborts `TypeError` at run time, where CPython raises `AttributeError`; that divergence is pinned by an `abort:` program and listed in [Where it differs](/report/limits/).

`isinstance` takes a type name as its second argument, and type names are compile-time keywords here, not values. Each admitted name sets one bit of a mask that codegen passes to the runtime helper:

| Type name | Mask bit |
|---|---|
[% for name, bit in data.subset.tables.isinstance_bits.items() %]
| `[[ name ]]` | [[ bit ]] |
[% endfor %]

`dict` is deliberately missing: class instances are dicts (below), so no run-time test could tell an instance from a dictionary, and `isinstance(x, dict)` is refused rather than answered wrongly.

## How a refusal works

Every refusal is built by one function and raised as one exception type:

[[ pydef("src/aython/frontend.py", "_unsupported") ]]

The prefix is the contract with the judge. A corpus program marked `# mvp: reject:<text>` passes when `compile_source` raises a `FrontendError` whose message contains `aython: unsupported:` and `<text>`; the judge never builds or runs it ([`judge._check_reject`](repo:src/aython/judge.py)). So every refusal message is part of the tested surface: changing one breaks the corpus program that pins it.

The corpus holds [[ data.subset.counts.total ]] such programs. The figure below runs each one through the real frontend at build time, stage by stage, and shows what comes back.

<figure class="widget">
<div data-widget="refusals" data-repo="[[ site.repo ]]"></div>
<figcaption>Every <code>reject</code> program in <code>tests/mvp/</code>, with the exact message the frontend refuses it with, the substring the judge requires (marked), which stage of <code>compile_source</code> refused it, and the line of <code>frontend.py</code> that raised it. Filter by category; Left and Right step through the list.</figcaption>
</figure>

By stage, the refusals split like this:

| Stage | Refusals | What it catches |
|---|---|---|
| [[ data.subset.stages.parse ]] | [[ data.subset.counts.stage.parse ]] | The one syntax error reshaped into a refusal (`try`/`else` with no `except`) |
| [[ data.subset.stages.imports ]] | [[ data.subset.counts.stage.imports ]] | Missing and circular modules, `import *`, unknown from-names, a module used as a value |
| [[ data.subset.stages.check ]] | [[ data.subset.counts.stage.check ]] | Every construct outside the subset, and every name read before it is assigned |

Several import programs are refused at the check stage, not the import stage: the import itself is fine, but the flattened result reads a name a function cannot see ([`rej_import_infn_bare.py`](repo:tests/mvp/rej_import_infn_bare.py)) or defines a function inside a function ([`rej_import_nested.py`](repo:tests/mvp/rej_import_nested.py)). The flattening never decides what is allowed; it rewrites, and the ordinary check decides.

::: takeaway Refuse by name, before anything exists
The frontend never emits partial output and never falls back to a slower general path for something it does not understand. A refusal names the construct (`for-else clause`, `except-as binding`, `method encode`), is raised before codegen runs, and is pinned by a corpus program so the message cannot drift.
:::

## Imports: one merged module

There are no module objects at run time. `_expand_imports` replaces every `import` statement with the imported module's own statements, renamed so they cannot collide, and hands the checker one merged module. The rules, from `_ImportJob` and `_ImportScope`:

- **The prefix.** A name defined at the top level of module `m` becomes `m` + `[[ data.subset.tables.module_sep ]]` + name. A dotted module `a.b` (the file `a/b.py`) uses `a__b__`. The entry program's own names keep no prefix.
- **Once, at the import point.** A module's statements are inlined where the first `import` of it stands and nowhere else, the way CPython's `sys.modules` cache makes a second import a no-op. Its top-level `print` calls therefore run at that point in the program, as they would under CPython.
- **`from m import x` copies.** For a variable it becomes an ordinary assignment `x = m__x`, so rebinding `x` afterwards leaves `m.x` alone, exactly as in CPython. For a function it is a call-site rename instead, because functions are not values in the subset.
- **`m.x` resolves statically** to `m__x`. Using `m` itself as a value is refused (`bare module name ... modules are not values`).
- **`__name__` is a constant**: `"__main__"` in the entry program and the dotted module name elsewhere, so the `if __name__ == "__main__":` guard works.
- **Where modules come from.** `m` means `m.py` beside the entry program (CPython's script-directory rule); relative imports resolve against the importing file's directory, up to [[ data.subset.tables.max_relative_level ]] leading dots. There is no standard library: `import os` is refused as a missing module.
- **Refused shapes**: circular imports (the message spells the cycle), `from m import *`, a name the module does not define, two modules that flatten to the same prefix (`a__b.py` beside `a/b.py`).

Here is the effect on a real program. The entry program and the module it imports:

[[ pyfile("tests/mvp/pass_import_from.py") ]]

[[ pyfile("tests/mvp/inc_import_from_helper.py") ]]

and the merged module the checker actually sees, printed back as Python with `ast.unparse` at build time:

```python
[[ data.subset.merged["pass_import_from.py"] ]]
```

The helper's `x = 10` and `def double` came first, where `import inc_import_from_helper` stood. The `from ... import x` became the copy `x = inc_import_from_helper__x`; the two later `from` lines produced nothing, because the module was already inlined and function names only rename call sites. The `# mvp: skip` marker keeps the judge from running the helper as a program of its own. CPython prints this for the entry program, and the judge requires the executable to print the same bytes:

```text
[[ python_output("tests/mvp/pass_import_from.py") ]]
```

## Classes: functions and dictionaries

A class in the subset has no run-time object. `_register_class` runs during the first pass and does three things to each class statement: it renames every method in place to `<Class>__<method>` and registers it as an ordinary function whose first parameter happens to be called `self`; it records the class's constant values; and it computes the class's method resolution order. An instance is a plain dictionary: `Counter()` compiles to a fresh dict, the class's constants copied into it, and a call to `Counter____init__` with that dict as the first argument. (The four underscores are `Counter` + `__` + `__init__`.)

```mermaid What the frontend makes of a class. The class statement leaves functions behind; construction and method calls become ordinary calls with the instance dict as the first argument.
flowchart LR
  subgraph before["class Counter (source)"]
    i["def #95;#95;init#95;#95;(self, start=0)"]
    b["def bump(self, step=1)"]
  end
  subgraph after["after the frontend and codegen"]
    fi["fn_Counter____init__(self, start)"]
    fb["fn_Counter__bump(self, step)"]
    mk["Counter(10):<br/>d = dict_new()<br/>fn_Counter____init__(d, 10)"]
    cb["c.bump(5):<br/>fn_Counter__bump(c, 5)"]
  end
  i --> fi
  b --> fb
  fi -.-> mk
  fb -.-> cb
  class fi,fb,mk,cb accent
```

The class program from the reader, after `compile_source` has renamed its methods:

```python
[[ data.subset.merged["pass_class_basic.py"] ]]
```

The call sites `c.read()` and `c.bump(5)` are untouched in the tree. They resolve at code-generation time, by method name alone: `bump` is defined by exactly one class in the program, so `c.bump(5)` can only mean `Counter__bump(c, 5)`. That is why the frontend insists that **method names are unique across the whole program** (`method fetch defined in multiple classes`) and refuses **overrides** (`method fetch overrides A.fetch`). With either, the right method would depend on the receiver's class at run time, and an instance is an untyped dict that does not know its class. Refusing both keeps every method call a direct call, with no dispatch code at all.

### The method resolution order

Values and `__init__` *can* come from several places, so their order matters. A class may have any number of bases, and the frontend computes the same C3 linearisation CPython uses:

[[ pydef("src/aython/frontend.py", "_c3_merge") ]]

A class's values are copied into each new instance along the reversed order (base first, so a subclass's value wins), and construction calls the nearest `__init__` in the order. For the classes of [`pass_multi_bases.py`](repo:tests/mvp/pass_multi_bases.py), the frontend's tables after compiling it read:

| Class | Direct bases | C3 order | Construction calls |
|---|---|---|---|
[% for row in data.subset.mro %]
[% if not row.name.startswith("inc_") %]
| `[[ row.name ]]` | [% if row.bases %]`[[ row.bases | join("`, `") ]]`[% else %](none)[% endif %] | [[ row.mro | join(" → ") ]] | [% if row.init %]`[[ row.init ]]`[% else %]no `__init__`: the dict is the instance[% endif %] |
[% endif %]
[% endfor %]

`DiaD` is the diamond: `DiaB` and `DiaC` both derive from `DiaA`, and only `DiaA` and `DiaC` define `__init__`. A depth-first search would reach `DiaA` through `DiaB` first and call `DiaA`'s constructor; C3 puts `DiaC` before `DiaA`, so `DiaD()` runs `DiaC.__init__`, as CPython does. The program prints `d.v` to pin it.

### What a class body may hold

| In a class body | What happens |
|---|---|
| `def` methods | Renamed to `<Class>__<name>` and registered as functions |
| `NAME = constant` (int, float, str, bool, `None`, or tuples of them) | Copied into every new instance before `__init__` runs |
| A docstring, `pass`, a bare annotation `x: int` | Skipped |
| `__slots__ = ("a", "b")` | Skipped: instances are dicts either way |
| A base `object`, `Exception`, any supported exception kind, `BaseException`, `EOFError` | Erased: contributes nothing to the order |
| Anything else (a mutable value, a nested class, a decorator, a keyword base) | Refused, naming it |

Exception bases are erased because nothing can observe them: `raise` admits only the built-in kinds, an `except` clause matches by kind number, never by class, and an instance of `class E(ValueError)` can never be raised as itself (constructing one in `raise` position is refused). The class stays a dict like any other.

::: warning Where classes differ from CPython
Classes are not values: `x = Counter`, `isinstance(c, Counter)` and `type(c)` are all refused. Reading a missing attribute aborts `KeyError`, because `c.x` is a dictionary lookup; CPython raises `AttributeError`. Only `__init__` among the special methods ever runs, so `__eq__`, `__repr__` or `__len__` would never be called; any `c.__x` use is refused.
:::

## Exceptions as kind numbers

The runtime carries an exception as a small integer, never an object. The frontend's table of kinds is the shared numbering, mirrored by `codegen.EXC_KIND_IDS` and the `exc_check` dispatch in `runtime.s`:

| Kind | Id | In `except` | In `raise` |
|---|---|---|---|
[% for name, id in data.subset.tables.exc_kinds.items() %]
| `[[ name ]]` | [[ id ]] | [% if id == 0 %]catches every kind[% else %]catches this kind[% if name == "RuntimeError" %], and `RecursionError` and `NotImplementedError` (its CPython subclasses)[% endif %][% endif %] | [% if id == 0 %]refused: `raise kind 'Exception'`[% else %]`raise [[ name ]]` or `raise [[ name ]](...)`[% endif %] |
[% endfor %]

Because there is no object, everything that needs one is refused: `except E as e` (`except-as binding`), `raise ... from ...`, and `raise Exception`. Arguments to `raise ValueError("bad")` are checked as expressions and then ignored, since the judge compares only the kind word on stderr. A bare `raise` is admitted only lexically inside an `except` body, where it re-raises that handler's kind. And `raise x` for any other name or call evaluates `x` and then raises `TypeError`, which is what CPython does for every value the subset can produce, since none of them is an exception instance.

## Where aython differs

Some differences start here, in what the frontend admits or leaves out; the full list, with the test that pins each, is in [Where it differs](/report/limits/).

| Construct | CPython | aython |
|---|---|---|
| A comprehension's loop variable | Local to the comprehension | Shares the enclosing scope and keeps its last value (`_check_comp_generators`) |
| A name assigned on only one branch, then read | `NameError` | Reads `None` (slots start as `None`) |
| Annotations | Kept for `__annotations__`; since 3.14 evaluated only when that is read | Never evaluated or checked (`_check_annassign`), and no `__annotations__` exists |
| `c.x` for a missing attribute | `AttributeError` | Aborts `KeyError` (instances are dicts) |
| `"s".append(1)` | `AttributeError` | Aborts `TypeError` (method names are not tied to types) |
| `import os` | The standard library | Refused: only sibling `.py` files exist |
| Integer literals | Unbounded | Refused outside the 64-bit range [[ data.subset.tables.int64_min ]] to [[ data.subset.tables.int64_max ]] (`int literal out of range`) |

## Where this lives

| Concept | Where |
|---|---|
| The entry point: parse, flatten, check | [`frontend.compile_source`](repo:src/aython/frontend.py) |
| The one reshaped syntax error | `frontend.parse_source`, `TRY_FINALLY_ELSE_MSG` |
| Two passes: register, then check | `check_program`, `_register_top_defs`, `_register_def`, `_register_class` |
| Statement and expression dispatch | `check_statement`, `check_expr` |
| Name rules (assigned before use, no globals) | `_check_name_load`, `_remember`, `_check_assign` |
| Builtin and method arities | `BUILTIN_ARITIES`, `METHOD_ARITIES`, `_check_call`, `_check_method_call` |
| The refusal prefix and error type | `UNSUPPORTED_PREFIX`, `_unsupported`, `FrontendError` |
| How the judge checks a refusal | [`judge._check_reject`](repo:src/aython/judge.py) |
| Import flattening | `_expand_imports`, `_ImportJob`, `_ImportScope`, `MODULE_PREFIX_SEP`, `MAX_RELATIVE_LEVEL` |
| Class flattening and C3 | `_register_class`, `_register_class_bases`, `_linearize_bases`, `_c3_merge` |
| Exception kinds | `EXC_KINDS`, `EXC_ERASED_BASES`, `_check_try`, `_check_raise` |
| The reject programs | [`tests/mvp/rej_*.py`](repo:tests/mvp) |
| The data on this page | [`docsite/figures/subset.py`](repo:docsite/figures/subset.py), [`docsite/static/widgets/refusals.js`](repo:docsite/static/widgets/refusals.js) |

## Check yourself

[[ quiz([
  {"q": "A module assigns `x = 10` and then defines `def f(): return x`. What does `aython run` do with it?",
   "choices": ["Prints 10 when `f()` is called, like CPython", "Refuses it before assembling anything: a function may only read its own slots", "Compiles it, and `f()` returns `None` at run time"],
   "answer": 1,
   "explain": "There are no globals or closures. `_check_name_load` refuses the read with `name 'x' is not assigned in this function (no globals or closures in MVP)`, and `compile_source` raises before codegen runs. `rej_global.py` pins it."},
  {"q": "After `from m import x` and then `x = 2`, what does `print(m.x)` print, if `m.py` set `x = 10`?",
   "choices": ["`2`: `x` and `m.x` are the same slot", "`10`: the import compiled to a copy `x = m__x`, and `m.x` reads `m__x`", "Nothing: reading `m.x` after a from-import is refused"],
   "answer": 1,
   "explain": "A from-imported variable becomes an ordinary assignment from the prefixed name. Rebinding the local leaves `m__x` alone, which is also what CPython does. `pass_import_from.py` prints exactly this."},
  {"q": "Why does the frontend refuse two unrelated classes that both define a method called `fetch`?",
   "choices": ["CPython forbids it too", "`c.fetch()` is resolved at compile time by name alone, and an instance is a dict that does not know its class", "The assembler cannot have two functions with the same name"],
   "answer": 1,
   "explain": "The flattened functions would be `A__fetch` and `B__fetch`, which the assembler accepts. The problem is the call site: codegen picks the function from the method name, with no receiver type to consult. Unique names (and no overrides) make every method call a direct call."},
  {"q": "In `class D(B, C)` where `B(A)` and `C(A)`, only `A` and `C` define `__init__`. Which one does `D()` run?",
   "choices": ["`A.__init__`, reached first through `B`", "`C.__init__`, because the C3 order is D, B, C, A", "Neither: the frontend refuses diamonds"],
   "answer": 1,
   "explain": "`_c3_merge` computes CPython's order, D → B → C → A, and construction takes the nearest class in it that defines `__init__`. `pass_multi_bases.py` pins this with `DiaD`."},
  {"q": "Which stage refuses `import os`?",
   "choices": ["Parsing: CPython's parser does not know `os`", "Import flattening: there is no `os.py` next to the program", "Checking: `check_statement` refuses every `import`"],
   "answer": 1,
   "explain": "`_ImportJob.load_module` looks for `os.py` beside the entry file and refuses with `import statement: missing module 'os'`. There is no standard library; only sibling files can be imported."},
]) ]]
