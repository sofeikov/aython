<section class="hero">
<p class="eyebrow">A Python subset on x86-64 Linux</p>
<h1>A small Python, compiled <em>down to the registers</em>.</h1>
<p class="lede">aython turns a small subset of Python into a native executable: no interpreter at run time, just the assembly a Python frontend emits and [[ "{:,}".format(data.runtime.lines) ]] lines of hand-written runtime underneath it. Every program in its corpus must print, byte for byte, what CPython prints. This site explains how all of it works, for a Python programmer who has never written assembly.</p>
<div class="cta">
<a class="btn primary" href="[[ root ]]report/">Read how it works</a>
<a class="btn" href="[[ root ]]start/">Get started</a>
<a class="btn" href="[[ root ]]reader/">Open the assembly reader</a>
</div>
</section>

<div class="stats">
<div><b>[[ data.corpus.programs ]]</b><span>corpus programs, each with a verdict CI checks on every push</span></div>
<div><b>[[ "{:,}".format(data.runtime.lines) ]]</b><span>lines of hand-written assembly in <code>runtime.s</code>, [[ data.runtime.symbol_count ]] exported symbols</span></div>
<div><b>[[ data.overview.ci.fuzz_programs ]]</b><span>randomly generated programs checked the same way on every push</span></div>
<div><b>[[ data.census.latest.accepted ]] / [[ data.census.latest.total ]]</b><span>files of CPython's own standard library the frontend accepts as they are</span></div>
</div>

## One line, all the way down

Here is a whole program from the test corpus:

[[ pyfile("tests/mvp/pass_arith.py") ]]

The frontend checks it, gives each of `x`, `y`, `z` and `w` an 8-byte slot on the stack, and writes assembly for every line. This is the part for `y = x + 1`, cut from what the real code generator emits for this file when the site is built:

[[ emit("tests/mvp/pass_arith.py", label="main_main", around="call int_add", context=12) ]]

Each value is a pointer to a small object in memory. The generated code takes its own reference to `x`'s object (`aython_incref`), boxes the constant `1` (`int_new`), and calls the runtime's `int_add`, which checks both types, adds, watches the overflow flag and returns a new object. Then it releases the two temporaries and puts the result in `y`'s slot, releasing whatever was there before. Nothing is implicit: every change of ownership is a `call` you can point at.

CPython prints this for the program, and the judge's rule is that the executable prints exactly the same bytes:

```text
[[ python_output("tests/mvp/pass_arith.py") ]]
```

## What you can learn here

The [report]([[ root ]]report/) builds the whole system up from nothing, teaching the assembly, the calling convention and the object model at the point each is needed.

<div class="cards">
<a class="card" href="[[ root ]]report/machine/"><h3>The machine</h3><p>Sixteen registers, a stack, and one calling convention: the dozen ideas every listing on this site rests on, taught from code aython emits.</p><span class="more">Start here →</span></a>
<a class="card" href="[[ root ]]report/objects/"><h3>Objects in memory</h3><p>A 16-byte header, a reference count, a type pointer. Who owns a value, when it is freed, and the arena it comes from.</p><span class="more">Objects →</span></a>
<a class="card" href="[[ root ]]report/frontend/"><h3>The frontend and the code generator</h3><p>How CPython's own parser is reused, how the subset is enforced construct by construct, and how a checked tree becomes assembly.</p><span class="more">Frontend →</span></a>
<a class="card" href="[[ root ]]report/runtime/"><h3>The runtime</h3><p>Integers that abort instead of overflowing, floats printed exactly as CPython prints them, and sets that iterate in CPython's own order.</p><span class="more">Runtime →</span></a>
<a class="card" href="[[ root ]]report/judge/"><h3>Proving it right</h3><p>Nobody reviews the assembly line by line. A differential judge, a leak probe and a fuzzer decide instead.</p><span class="more">The judge →</span></a>
<a class="card" href="[[ root ]]report/parser/"><h3>Python without Python</h3><p>A tokenizer and a parser written in assembly, checked on every corpus file against Python references, the parser's built on CPython's own <code>ast</code>.</p><span class="more">The parser track →</span></a>
</div>

## What exists

A frontend and code generator in Python (`src/aython/`), the runtime in `runtime.s`, a corpus of [[ data.corpus.programs ]] programs under `tests/mvp/` ([[ data.corpus.counts.pass ]] that must match CPython's output, [[ data.corpus.counts.error ]] that must fail with CPython's error kind, [[ data.corpus.counts.abort ]] that pin a documented difference or a failure CPython cannot reproduce, [[ data.corpus.counts.reject ]] that must be refused), a fuzzer, a benchmark harness with results from one native x86-64 machine, a census of the standard library, and the first stages of a parser written in assembly under `parser/`. What the subset admits is summed up in [Get started]([[ root ]]start/#what-the-subset-admits); where it behaves differently from CPython is in [its own chapter]([[ root ]]report/limits/).
