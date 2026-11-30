Pick a program. On the left is the Python, in the middle the assembly the real frontend and code generator emit for it, and on the right a helper from `runtime.s`. Select a line of Python and the assembly its statement produced is marked; select a line of assembly and the statement that produced it is marked. Every `call` into the runtime is a link: select it and the helper opens on the right.

<figure class="widget">
<div data-widget="reader" data-repo="[[ site.repo ]]"></div>
<figcaption>Corpus programs with their generated assembly and runtime helpers, all produced from the repository when this site was built. Accent marks the lines a statement emitted itself; the fainter mark is code from statements nested inside it, such as a loop body or a function body. Underlined names are calls and jumps: runtime helpers open on the right, labels move to that label. The Python and assembly panes take Up and Down; Enter follows a call.</figcaption>
</figure>

## What to try

[% for ex in data.examples.examples %]
- **[[ ex.title ]]** ([`[[ ex.name ]]`](repo:[[ ex.path ]])): [[ ex.note ]]
[% endfor %]

## How the mapping is made

The code generator writes a `# line N:` comment at the start of every statement, which is enough to read by eye but not to tell where a statement's code *ends*: an `if` contains its branches, a function contains its body, and a `finally` body is emitted more than once. So the site does not parse comments. At build time, [`docsite/figures/_spans.py`](repo:docsite/figures/_spans.py) wraps four functions of [`codegen.py`](repo:src/aython/codegen.py) for one run: `_emit_stmt` (every statement), `_emit_function` (a whole function), and `_emit_def_defaults` and `_emit_class_defaults` (what a `def` or `class` statement does where it stands). Each wrapper puts a marker line before and after the lines the real function returned. The markers are then removed, and the result must equal, byte for byte, the assembly `aython run` would assemble; if it does not, the build stops. Nothing in `src/aython` is changed, and no mapping is shown for any assembly other than the real one.

Each assembly line belongs to the innermost statement whose emitter produced it. Lines that belong to none are the file's directives, `main_main`'s own prologue and epilogue, and the data sections. For an imported module, the frontend's parser is wrapped the same way to remember which file each statement came from, so the helper module's lines are marked in its own file.

## How to read a helper

Every helper borrows its arguments and returns a new owned reference, or nothing. A few rules cover most of what the listings do:

| You see | It means | Explained in |
|---|---|---|
| `mov rax, [rbp-8]` then `call aython_incref` | Reading a variable: the expression takes its own reference | [Emitting assembly](/report/codegen/#every-value-is-owned-by-someone) |
| `mov [rbp-40], rax` after a `call` | Parking a value in memory before the next call can overwrite `rax` | [Emitting assembly](/report/codegen/#every-value-is-owned-by-someone) |
| `call aython_not`, then `cmp rax, rcx` against `aython_false` | Every branch test, whatever its type | [Emitting assembly](/report/codegen/#if) |
| `mov r10d, N` before `call fn_...` | The argument count, checked by the callee | [Emitting assembly](/report/codegen/#calls-and-the-calling-convention) |
| `jne abort_type`, `jmp abort_runtime` | A failure: unwind to a handler, or print `aython: <Kind>` and exit 1 | [Emitting assembly](/report/codegen/#exceptions-as-jumps) |
| `call exc_push` ... `call exc_pop` | A `try` body | [Emitting assembly](/report/codegen/#exceptions-as-jumps) |
| `fn_Counter__bump`, `inc_import_from_helper__double` | A method or an imported function, flattened by the frontend | [The frontend](/report/frontend/#classes-functions-and-dictionaries) |

The object layout behind every `[rax + 8]` and `[rax + 16]` is in [Objects in memory](/report/objects/), and the helpers one by one in [The runtime](/report/runtime/).
