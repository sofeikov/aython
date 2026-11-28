"""Differential fuzzer: random subset programs vs CPython, by seed.

Generates straight-line-plus-branches programs (assign, arithmetic,
lists, ``print``/``len``/``append``, ``if``, bounded ``while``, and
non-recursive user functions), builds each with the judge pipeline, and
compares ELF vs CPython exactly like ``judge.check_file`` does — but
without needing a ``# mvp:`` marker, since the generator only emits
in-subset constructs.

Termination is by construction, not timeout: ``while`` loops are always
``i = 0`` ... ``while i < K`` with the increment unconditionally last in
the body (no ``if`` inside loop bodies), and calls form a DAG (later
functions may call earlier ones only; recursion stays in the curated
corpus). Integer literals stay small so i64 overflow cannot occur; any
``OverflowError``-vs-success split would be the documented bigint
divergence and is classified separately rather than failing.

Usage: ``uv run aython fuzz --count 200 --seed 7``.
"""

import logging
import random
import re
import shutil
import subprocess
from dataclasses import dataclass, field
from pathlib import Path

from . import codegen, frontend
from .judge import ENTRY_SYMBOL, build_program, find_runtime, run_cpython, run_elf

log = logging.getLogger(__name__)

# Generation bounds. Small literals keep every arithmetic result inside
# i64 (no overflow possible); small loop bounds keep output short.
INT_LO = -20
INT_HI = 20
MAX_LIST_LEN = 4
MAX_LOOP = 5
MAX_STMTS = 6
MAX_NEST = 2
MAX_FUNCS = 2
MAX_PARAMS = 2
MAX_ARGS = 3
# Exit statuses and kinds.
EXIT_OK = 0
# CPython traceback kind, e.g. "ZeroDivisionError: ..." on the last line.
TRACEBACK_KIND = re.compile(r"^(\w+)(Error|Warning|Exception)?", re.MULTILINE)
AYTHON_KIND = re.compile(r"aython: (\w+)")
KNOWN_DIVERGENCE = "OverflowError"


@dataclass
class Env:
    """Names the generator may use, with tracked shapes.

    Args:
        ints: Variables known to hold ints.
        lists: List variables mapped to their exact current length.
        strs: String variables mapped to their exact byte length.
        dicts: Dict variables mapped to (length, set of present keys).
        funcs: Defined functions mapped to parameter counts.
    """

    ints: list[str] = field(default_factory=list)
    lists: dict[str, int] = field(default_factory=dict)
    strs: dict[str, int] = field(default_factory=dict)
    dicts: dict[str, tuple[int, set[int]]] = field(default_factory=dict)
    funcs: dict[str, int] = field(default_factory=dict)


# ASCII-only pool for generated literals (non-ASCII is refused outright).
STR_LITERALS = ["hi", "hey", "abc", "x", "yo!", "a b", "", "q"]
# Exception kinds the fuzzer may raise or catch (runtime-supported set,
# mirroring frontend.EXC_KINDS minus the catch-all ``Exception``).
TRY_KINDS = ["TypeError", "IndexError", "KeyError", "ValueError", "RuntimeError", "ZeroDivisionError", "OverflowError", "MemoryError", "RecursionError"]


class Fuzzer:
    """Seeded generator for terminating subset programs.

    Args:
        rng: Seeded random source; same seed replays the same stream.
    """

    def __init__(self, rng: random.Random) -> None:
        """Seed the generator.

        Args:
            rng: Random source controlling every choice below.
        """
        self.rng = rng
        self.var_seq = 0

    def fresh(self, prefix: str = "v") -> str:
        """Mint a variable name never used before in this program.

        Args:
            prefix: Name stem; a counter keeps it unique.

        Returns:
            A fresh identifier like ``v3``.
        """
        self.var_seq += 1
        return f"{prefix}{self.var_seq}"

    def int_expr(self, env: Env, depth: int) -> str:
        """Render a small integer expression (never divides by zero).

        Division and modulo take nonzero literal divisors; everything
        else recurses with a depth cap. Values stay far inside i64.

        Args:
            env: Names available for operands.
            depth: Remaining nesting budget; 0 forces a leaf.

        Returns:
            Source text of the expression.
        """
        r = self.rng
        if depth <= 0 or (env.ints and r.random() < 0.4):
            if env.ints and r.random() < 0.5:
                return r.choice(env.ints)
            return str(r.randint(INT_LO, INT_HI))
        op = r.choice(["+", "-", "*", "//", "%"])
        left = self.int_expr(env, depth - 1)
        if op in ("//", "%"):
            right = str(r.choice([d for d in range(INT_LO, INT_HI + 1) if d != 0]))
        else:
            right = self.int_expr(env, depth - 1)
        return f"({left} {op} {right})"

    def cmp_test(self, env: Env) -> str:
        """Render a comparison (or ``not``-wrapped truthiness probe).

        With a small probability two tests are joined with ``and`` or
        ``or`` to exercise short-circuiting; operands are pure (no
        calls, no mutation), so skipping one is unobservable.

        Args:
            env: Names available for operands.

        Returns:
            Source text of a boolean-valued test.
        """
        test = self._cmp_atom(env)
        if self.rng.random() < 0.25:
            other = self._cmp_atom(env)
            return f"({test} {self.rng.choice(['and', 'or'])} {other})"
        return test

    def _cmp_atom(self, env: Env) -> str:
        """Render one comparison or truthiness probe for ``cmp_test``.

        Args:
            env: Names available for operands.

        Returns:
            Source text of a single test with no top-level ``and``/``or``.
        """
        r = self.rng
        if env.strs and r.random() < 0.12:
            a = r.choice(sorted(env.strs) + [repr(r.choice(STR_LITERALS))])
            b = r.choice(sorted(env.strs) + [repr(r.choice(STR_LITERALS))])
            return f"{a} {r.choice(['==', '!='])} {b}"
        if len(env.dicts) >= 2 and r.random() < 0.08:
            names = sorted(env.dicts)
            return f"{names[0]} {r.choice(['==', '!='])} {names[1]}"
        if env.ints and r.random() < 0.7:
            a = r.choice(env.ints + [str(r.randint(INT_LO, INT_HI))])
            b = r.choice(env.ints + [str(r.randint(INT_LO, INT_HI))])
            return f"{a} {r.choice(['<', '<=', '==', '!=', '>', '>='])} {b}"
        v = r.choice(env.ints) if env.ints else str(r.randint(0, 5))
        return f"not {v}" if r.random() < 0.5 else v

    def printable(self, env: Env) -> str:
        """Render one printable argument expression.

        Args:
            env: Names available for operands.

        Returns:
            Source text of an int/bool/None/list/str/dict expression.
        """
        r = self.rng
        choices = ["int"]
        if env.lists:
            choices.append("list")
        if env.strs or r.random() < 0.25:
            choices.append("str")
        if env.dicts:
            choices.append("dict")
        if r.random() < 0.2:
            choices.append("const")
        kind = r.choice(choices)
        if kind == "list":
            name = r.choice(sorted(env.lists))
            return name if r.random() < 0.7 else f"len({name})"
        if kind == "str":
            if env.strs and r.random() < 0.7:
                name = r.choice(sorted(env.strs))
                return name if r.random() < 0.7 else f"len({name})"
            return repr(r.choice(STR_LITERALS))
        if kind == "dict":
            name = r.choice(sorted(env.dicts))
            return name if r.random() < 0.7 else f"len({name})"
        if kind == "const":
            return r.choice(["True", "False", "None"])
        base = self.int_expr(env, 2)
        if r.random() < 0.15:
            other = self.int_expr(env, 1)
            return f"({base} {r.choice(['and', 'or'])} {other})"
        return base

    def stmt(self, env: Env, nest: int, in_loop: bool, scope: list[str] | None) -> list[str]:
        """Render 1+ lines for one random statement.

        Loop bodies skip ``if`` (the increment must stay unconditional)
        and function bodies are validated against their own scope.

        Args:
            env: Tracked names; updated in place for assignments.
            nest: Remaining block-nesting budget.
            in_loop: True inside a ``while`` body (no ``if`` emitted).
            scope: None at top level; the owning function slots inside
                a body (reads must resolve there).

        Returns:
            Source lines for the statement.
        """
        r = self.rng
        kinds = ["assign", "print", "listop", "strop", "dictop"]
        if nest > 0 and not in_loop:
            kinds.append("if")
            kinds.append("try")
        if nest > 0:
            kinds.append("while")
        kind = r.choice(kinds)
        if kind == "assign":
            return [self.assign(env, scope)]
        if kind == "print":
            args = ", ".join(self.printable(env) for _ in range(r.randint(1, 3)))
            return [f"print({args})"]
        if kind == "listop":
            return self.listop(env, scope)
        if kind == "strop":
            return self.strop(env, scope)
        if kind == "dictop":
            return self.dictop(env, scope)
        if kind == "if":
            return self.if_stmt(env, nest, scope)
        if kind == "try":
            return self.try_stmt(env, nest, scope)
        return self.while_stmt(env, nest, scope)

    def assign(self, env: Env, scope: list[str] | None) -> str:
        """Render an int assignment, rebinding or defining a name.

        The value is generated before the target is registered, so a
        fresh name can never read itself (``v = v`` is a NameError in
        CPython and a refusal here).

        Args:
            env: Tracked names; the target is recorded as an int.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One assignment line.
        """
        r = self.rng
        if env.ints and r.random() < 0.5:
            target = r.choice(env.ints)
        else:
            target = self.fresh()
        value = self.int_expr(env, 2)
        if target not in env.ints:
            env.ints.append(target)
            if scope is not None:
                scope.append(target)
        return f"{target} = {value}"

    def snapshot(self, env: Env) -> tuple[list[str], dict[str, int], dict[str, int], dict[str, tuple[int, set[int]]]]:
        """Copy the readable pool for branch-local restoration.

        Args:
            env: Tracked names to snapshot.

        Returns:
            Independent copies of the int list and the shape maps.
        """
        return (
            list(env.ints),
            dict(env.lists),
            dict(env.strs),
            {k: (n, set(ks)) for k, (n, ks) in env.dicts.items()},
        )

    def restore(self, env: Env, snap: tuple[list[str], dict[str, int], dict[str, int], dict[str, tuple[int, set[int]]]]) -> None:
        """Restore the readable pool, dropping branch-born names.

        Slots created inside the branch keep existing (the frontend
        registered them), but later reads must not see values that only
        exist when the branch runs — CPython would raise NameError on
        the untaken path. Lengths likewise revert: appends inside an
        untaken branch never happened.

        Args:
            env: Tracked names to restore in place.
            snap: Snapshot taken before the branch.
        """
        ints, lists, strs, dicts = snap
        env.ints[:] = ints
        env.lists.clear()
        env.lists.update(lists)
        env.strs.clear()
        env.strs.update(strs)
        env.dicts.clear()
        env.dicts.update({k: (n, set(ks)) for k, (n, ks) in dicts.items()})

    def listop(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render a list display, append, store, or length print.

        Lengths are tracked exactly (no aliasing generated), so every
        index is in range and every divisor nonzero.

        Args:
            env: Tracked names with exact list lengths; updated in place.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One or two source lines.
        """
        r = self.rng
        if not env.lists or r.random() < 0.4:
            name = self.fresh("a")
            n = r.randint(0, MAX_LIST_LEN)
            env.lists[name] = n
            if scope is not None:
                scope.append(name)
            elts = ", ".join(self.int_expr(env, 1) for _ in range(n))
            return [f"{name} = [{elts}]"]
        name = r.choice(sorted(env.lists))
        op = r.choice(["append", "store", "load", "len"])
        if op == "append":
            env.lists[name] += 1
            return [f"{name}.append({self.int_expr(env, 1)})"]
        if op == "store" and env.lists[name] > 0:
            idx = r.randrange(env.lists[name])
            return [f"{name}[{idx}] = {self.int_expr(env, 1)}"]
        if op == "load" and env.lists[name] > 0:
            idx = r.randrange(env.lists[name])
            tmp = self.fresh()
            env.ints.append(tmp)
            if scope is not None:
                scope.append(tmp)
            return [f"{tmp} = {name}[{idx}]"]
        return [f"print(len({name}))"]

    def strop(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render a str display, concat, repeat, index, slice, or compare.

        Lengths are tracked exactly (no aliasing generated). Slices
        always succeed (clamped), so only plain indexing needs a
        nonempty string.

        Args:
            env: Tracked names with exact string lengths; updated in place.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One or two source lines.
        """
        r = self.rng
        if not env.strs or r.random() < 0.4:
            name = self.fresh("s")
            lit = r.choice(STR_LITERALS)
            env.strs[name] = len(lit)
            if scope is not None:
                scope.append(name)
            return [f"{name} = {lit!r}"]
        name = r.choice(sorted(env.strs))
        op = r.choice(["concat", "repeat", "index", "slice", "len", "eq"])
        if op == "concat":
            other = r.choice(STR_LITERALS)
            env.strs[name] += len(other)
            return [f"{name} = {name} + {other!r}"]
        if op == "repeat":
            k = r.randint(0, 3)
            env.strs[name] *= k
            return [f"{name} = {name} * {k}"]
        if op == "index" and env.strs[name] > 0:
            idx = r.randrange(env.strs[name])
            return [f"print({name}[{idx}])"]
        if op == "slice":
            n = env.strs[name]
            a = r.randint(-2, n + 1)
            b = r.randint(-2, n + 1)
            return [f"print({name}[{a}:{b}])"]
        if op == "eq":
            other = r.choice(sorted(env.strs) + [repr(r.choice(STR_LITERALS))])
            return [f"print(({name} == {other}))"]
        return [f"print(len({name}))"]

    def dictop(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render a dict display, store, lookup, or length print.

        Keys are small ints tracked exactly, so lookups always hit and
        ``in``-style misses never occur. Values stay ints, keeping the
        int pool sound for later arithmetic.

        Args:
            env: Tracked names with exact key sets; updated in place.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One or two source lines.
        """
        r = self.rng
        if not env.dicts or r.random() < 0.4:
            name = self.fresh("d")
            keys = r.sample(range(0, 20), r.randint(0, 3))
            env.dicts[name] = (len(keys), set(keys))
            if scope is not None:
                scope.append(name)
            pairs = ", ".join(f"{k}: {self.int_expr(env, 1)}" for k in keys)
            return [f"{name} = {{{pairs}}}"]
        name = r.choice(sorted(env.dicts))
        length, keys = env.dicts[name]
        op = r.choice(["store_new", "store_old", "get", "len", "eq"])
        if op == "store_new":
            fresh = [k for k in range(0, 20) if k not in keys]
            if not fresh:
                op = "len"
            else:
                k = r.choice(fresh)
                keys.add(k)
                env.dicts[name] = (len(keys), keys)
                return [f"{name}[{k}] = {self.int_expr(env, 1)}"]
        if op == "store_old" and keys:
            k = r.choice(sorted(keys))
            return [f"{name}[{k}] = {self.int_expr(env, 1)}"]
        if op == "get" and keys:
            k = r.choice(sorted(keys))
            return [f"print({name}[{k}])"]
        if op == "eq" and len(env.dicts) >= 2:
            other = r.choice(sorted(n for n in env.dicts if n != name))
            return [f"print(({name} == {other}))"]
        return [f"print(len({name}))"]

    def if_stmt(self, env: Env, nest: int, scope: list[str] | None) -> list[str]:
        """Render an ``if``/``else`` with straight-line branches.

        Args:
            env: Tracked names shared by both branches.
            nest: Remaining nesting budget for the branches.
            scope: Enclosing function slots, or None at top level.

        Returns:
            Source lines for the whole statement.
        """
        test = self.cmp_test(env)
        lines = [f"if {test}:"]
        snap = self.snapshot(env)
        for _ in range(self.rng.randint(1, 3)):
            for line in self.stmt(env, 0, False, scope):
                lines.append(f"    {line}")
        self.restore(env, snap)
        if self.rng.random() < 0.6:
            lines.append("else:")
            for _ in range(self.rng.randint(1, 3)):
                for line in self.stmt(env, 0, False, scope):
                    lines.append(f"    {line}")
            self.restore(env, snap)
        return lines

    def while_stmt(self, env: Env, nest: int, scope: list[str] | None) -> list[str]:
        """Render a provably terminating counter loop.

        Bodies are straight-line only with the increment unconditionally
        last, so the counter always reaches the bound.

        Args:
            env: Tracked names; the counter is (re)defined as an int.
            nest: Unused beyond 0 (bodies do not nest further branches).
            scope: Enclosing function slots, or None at top level.

        Returns:
            Source lines for the counter setup plus loop.
        """
        r = self.rng
        ctr = self.fresh("i")
        if ctr not in env.ints:
            env.ints.append(ctr)
        if scope is not None and ctr not in scope:
            scope.append(ctr)
        bound = r.randint(1, MAX_LOOP)
        lines = [f"{ctr} = 0", f"while {ctr} < {bound}:"]
        snap = self.snapshot(env)
        for _ in range(r.randint(0, 2)):
            for line in self.stmt(env, 0, True, scope):
                if line.startswith(f"{ctr} ="):
                    continue
                lines.append(f"    {line}")
        self.restore(env, snap)
        lines.append(f"    {ctr} = {ctr} + 1")
        return lines

    def for_stmt(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render a ``for`` loop over a fresh anonymous iterable.

        The iterable is always built inline (never a tracked name), so
        body statements cannot mutate or rebind what is being iterated:
        every loop terminates after a bounded number of passes. Bodies
        allow ``if`` and ``while`` (fresh counters); nested ``for`` never
        appears because ``stmt`` does not offer it.

        Args:
            env: Tracked names; the fresh target is dropped afterwards
                (CPython leaks it, but forgetting it is always sound).
            scope: Enclosing function slots, or None at top level.

        Returns:
            Source lines for the loop.
        """
        r = self.rng
        kind = r.choice(["list", "str", "range", "dict"])
        if kind == "list":
            elts = ", ".join(self.int_expr(env, 1) for _ in range(r.randint(0, 4)))
            iterable = f"[{elts}]"
        elif kind == "str":
            iterable = repr(r.choice(STR_LITERALS))
        elif kind == "dict":
            pairs = ", ".join(f"{k}: {self.int_expr(env, 1)}" for k in r.sample(range(20), r.randint(1, 3)))
            iterable = "{" + pairs + "}"
        else:
            lo = r.randint(0, 5)
            hi = lo + r.randint(0, 5)
            if r.random() < 0.25:
                step = -r.randint(1, 3)
                iterable = f"range({hi}, {lo}, {step})"
            elif lo == 0 and r.random() < 0.5:
                iterable = f"range({hi})"
            else:
                step = r.choice([1, 1, 2, 3])
                iterable = f"range({lo}, {hi})" if step == 1 else f"range({lo}, {hi}, {step})"
        target = self.fresh("x")
        lines = [f"for {target} in {iterable}:"]
        snap = self.snapshot(env)
        # Track the target by element type so later reads stay sound:
        # ints stay ints, one-char strings go in the str pool (len 1).
        # Everything else would abort the same way on both sides.
        if kind == "str":
            env.strs[target] = 1
        else:
            env.ints.append(target)
        if scope is not None:
            scope.append(target)
        for _ in range(r.randint(1, 3)):
            for line in self.stmt(env, 1, False, scope):
                lines.append(f"    {line}")
        self.restore(env, snap)
        return lines

    def try_stmt(self, env: Env, nest: int, scope: list[str] | None) -> list[str]:
        """Render a ``try``/``except`` around generated bodies.

        Handler kinds are sampled from the runtime's supported set plus
        catch-alls; bodies use straight-line statements at one nesting
        level lower, so ``try`` never nests in itself here (nested
        ``try`` still gets corpus coverage). Names bound inside are
        forgotten afterwards, exactly like ``if`` branches.

        Args:
            env: Tracked names shared by the body and handlers.
            nest: Remaining nesting budget; bodies emit at ``nest - 1``.
            scope: Enclosing function slots, or None at top level.

        Returns:
            Source lines for the whole statement.
        """
        r = self.rng
        sub = max(nest - 1, 0)
        lines = ["try:"]
        snap = self.snapshot(env)
        for _ in range(r.randint(1, 3)):
            if r.random() < 0.15:
                lines.append(f"    raise {r.choice(TRY_KINDS)}")
            else:
                for line in self.stmt(env, sub, False, scope):
                    lines.append(f"    {line}")
        self.restore(env, snap)
        kinds = [k for k in TRY_KINDS if r.random() < 0.4]
        if not kinds or r.random() < 0.25:
            kinds.append(r.choice(["", "Exception"]))
        for kind in kinds[:2]:
            lines.append(f"except {kind}:" if kind else "except:")
            for _ in range(r.randint(1, 2)):
                for line in self.stmt(env, 0, False, scope):
                    lines.append(f"    {line}")
            self.restore(env, snap)
        return lines

    def funcdef(self, env: Env, fname: str, nparams: int) -> list[str]:
        """Render one non-recursive function definition.

        Bodies use straight-line code plus ``if``; calls may only target
        earlier functions (DAG, so every call terminates).

        Args:
            env: Top-level tracked names for call arguments.
            fname: Fresh function name.
            nparams: Positional parameter count (0-2).

        Returns:
            Source lines for the whole definition.
        """
        r = self.rng
        params = [f"p{i}" for i in range(nparams)]
        slots: list[str] = list(params)
        local = Env(ints=list(params), lists={}, funcs=dict(env.funcs))
        lines = [f"def {fname}({', '.join(params)}):"]
        body: list[str] = []
        for _ in range(r.randint(1, 4)):
            for line in self.stmt(local, 1, False, slots):
                body.append(f"    {line}")
        if r.random() < 0.7:
            body.append(f"    return {self.printable(local)}")
        else:
            body.append("    return")
        return lines + body

    def program(self) -> str:
        """Render one complete terminating program.

        Functions come first (top-level ``def``), then main-line code
        with calls only to already-defined functions.

        Returns:
            Full source text ending in a newline.
        """
        r = self.rng
        env = Env()
        chunks: list[str] = []
        for fi in range(r.randint(0, MAX_FUNCS)):
            fname = f"f{fi}"
            env.funcs[fname] = r.randint(0, MAX_PARAMS)
        for fname, nparams in env.funcs.items():
            chunks.extend(self.funcdef(env, fname, nparams))
        for _ in range(r.randint(3, MAX_STMTS)):
            chunks.extend(self.top_stmt(env))
        return "\n".join(chunks) + "\n"

    def top_stmt(self, env: Env) -> list[str]:
        """Render one top-level statement, possibly a call.

        Args:
            env: Top-level tracked names.

        Returns:
            Source lines for the statement.
        """
        r = self.rng
        if env.funcs and r.random() < 0.3:
            fname = r.choice(sorted(env.funcs))
            nparams = env.funcs[fname]
            # Bodies model every param as an int (arithmetic, ordering),
            # so arguments must be int-valued; a string argument reaching
            # `p0 < p0` would be the documented string-ordering divergence,
            # not a bug. Return values stay unrestricted: they only ever
            # flow into print or a bare call.
            args = ", ".join(self.int_expr(env, 2) for _ in range(nparams))
            if r.random() < 0.5:
                return [f"print({fname}({args}))" if args else f"print({fname}())"]
            call = f"{fname}({args})" if args else f"{fname}()"
            return [call]
        if r.random() < 0.2:
            return self.for_stmt(env, None)
        return self.stmt(env, MAX_NEST, False, None)


def extract_kind(side: str, text: bytes) -> str | None:
    """Pull the error kind out of stderr text.

    Args:
        side: ``"elf"`` (``aython: <Kind>`` lines) or ``"py"`` (a
            CPython traceback whose last line names the error).
        text: Raw stderr bytes.

    Returns:
        The kind word (``ZeroDivisionError``), or None if unparseable.
    """
    decoded = text.decode("utf-8", errors="replace")
    if side == "elf":
        match = AYTHON_KIND.search(decoded)
        return match.group(1) if match else None
    lines = [line for line in decoded.splitlines() if line.strip()]
    if not lines:
        return None
    match = TRACEBACK_KIND.match(lines[-1].strip())
    return match.group(1) if match else None


def compare_runs(
    elf_out: bytes,
    elf_rc: int,
    elf_err: bytes,
    py_out: bytes,
    py_rc: int,
    py_err: bytes,
    elf_timed_out: bool = False,
    py_timed_out: bool = False,
) -> tuple[bool, str, str]:
    """Judge one ELF-vs-CPython pair without a corpus marker.

    Args:
        elf_out: ELF stdout bytes.
        elf_rc: ELF exit status.
        elf_err: ELF stderr bytes.
        py_out: CPython stdout bytes.
        py_rc: CPython exit status.
        py_err: CPython stderr bytes.
        elf_timed_out: True if the ELF hit the timeout.
        py_timed_out: True if CPython hit the timeout.

    Returns:
        ``(ok, bucket, detail)`` where bucket is one of ``pass``,
        ``both-abort``, ``known-divergence`` (documented bigint gap),
        or ``mismatch``.
    """
    if elf_timed_out or py_timed_out:
        return False, "mismatch", "timeout (non-termination?)"
    if elf_rc == EXIT_OK and py_rc == EXIT_OK:
        if elf_out == py_out:
            return True, "pass", f"{len(elf_out)} stdout bytes match"
        return False, "mismatch", f"stdout differs: {elf_out!r} vs {py_out!r}"
    if elf_rc != EXIT_OK and py_rc != EXIT_OK:
        elf_kind = extract_kind("elf", elf_err)
        py_kind = extract_kind("py", py_err)
        if elf_kind and elf_kind == py_kind:
            return True, "both-abort", f"both abort {elf_kind}"
        return False, "mismatch", f"error kinds differ: ELF {elf_kind!r} vs CPython {py_kind!r}"
    if elf_rc != EXIT_OK and py_rc == EXIT_OK:
        elf_kind = extract_kind("elf", elf_err)
        if elf_kind == KNOWN_DIVERGENCE:
            return True, "known-divergence", "i64 overflow aborts where CPython bigints on"
        return False, "mismatch", f"ELF aborts ({elf_kind!r}) where CPython exits 0"
    return False, "mismatch", "ELF exits 0 where CPython fails"


def check_source(source: Path, runtime_src: Path, name: str) -> tuple[bool, str, str]:
    """Build and differentially check one generated program.

    Frontend refusals and toolchain crashes are verdicts too (a fuzzer
    must never emit them, so they fail loudly with the seed attached).

    Args:
        source: Fuzzed ``.py`` file.
        runtime_src: Path to ``runtime.s``.
        name: Display name for the verdict.

    Returns:
        ``(ok, bucket, detail)`` as in ``compare_runs``.
    """
    try:
        elf_path = build_program(source, runtime_src)
    except frontend.FrontendError as exc:
        return False, "mismatch", f"frontend refused generated program: {exc}"
    except subprocess.CalledProcessError as exc:
        return False, "mismatch", f"toolchain failed: {exc}"
    from .judge import run_cpython, run_elf

    elf_out, elf_err, elf_rc, elf_timed_out = run_elf(elf_path)
    py_out, py_err, py_rc, py_timed_out = run_cpython(source)
    return compare_runs(elf_out, elf_rc, elf_err, py_out, py_rc, py_err, elf_timed_out, py_timed_out)


def fuzz(count: int, seed: int, out_dir: Path, runtime_src: Path) -> int:
    """Generate, check, and report on ``count`` seeded programs.

    Every program is kept on disk (they are tiny) so any failure
    reproduces from the printed seed and file name.

    Args:
        count: How many programs to generate.
        seed: Base seed; program ``i`` uses ``seed + i``.
        out_dir: Directory for generated sources (created fresh).
        runtime_src: Path to ``runtime.s``.

    Returns:
        Process exit status: 0 when every program passes or lands in a
        known bucket, 1 on the first unexpected mismatch (the rest are
        skipped so the report stays short).
    """
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True)
    buckets: dict[str, int] = {}
    for i in range(count):
        rng = random.Random(seed + i)
        fuzzer = Fuzzer(rng)
        path = out_dir / f"fuzz_{i:04d}.py"
        path.write_text(fuzzer.program(), encoding="utf-8")
        ok, bucket, detail = check_source(path, runtime_src, path.name)
        buckets[bucket] = buckets.get(bucket, 0) + 1
        if ok:
            log.info("ok %s [%s] %s", path.name, bucket, detail)
        else:
            log.error("FAIL %s [%s] %s (seed %d)", path.name, bucket, detail, seed + i)
            log.error("reproduce: uv run aython check %s --runtime runtime.s", path)
            break
    summary = ", ".join(f"{k}: {v}" for k, v in sorted(buckets.items()))
    log.info("fuzz done: %s", summary)
    return EXIT_OK if "mismatch" not in buckets else 1
