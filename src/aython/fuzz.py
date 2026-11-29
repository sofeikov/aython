"""Differential fuzzer: random subset programs vs CPython, by seed.

Generates straight-line-plus-branches programs (assign, int/float
arithmetic with promotion, lists, tuples, ``print``/``len``/``append``,
str/dict/set methods, everyday builtins, comprehensions, ``in``/``is``,
chained comparisons, ``read_file``/``argv``/``exit``, ``if``, bounded ``while``/``for``,
non-recursive user functions, and class hierarchies with constant
values (single-inheritance pairs, or two-base subclasses exercising
C3 MRO value/``__init__`` resolution)), builds each with the judge pipeline, and
compares ELF vs CPython exactly like ``judge.check_file`` does — but
without needing a ``# mvp:`` marker, since the generator only emits
in-subset constructs.

Termination is by construction, not timeout: ``while`` loops are always
``i = 0`` ... ``while i < K`` with the increment unconditionally last in
the body (no ``if`` inside loop bodies), ``for`` loops iterate fresh
bounded anonymous iterables (never a tracked name being mutated) and
comprehensions use single- or multi-``for`` shapes with ``if`` filters
plus optional one-level nesting, and calls
form a DAG (later functions may call earlier ones only; recursion stays
in the curated corpus). Integer literals stay small and ``**`` takes
small non-negative literal exponents 0-4, so i64 overflow needs a tall
power tower; any ``OverflowError``-vs-success split would be the
documented bigint divergence and is classified separately rather than
failing. Floats stay finite and small (no inf/nan literals; verified
separately that inf/nan print and compute identically on both sides, so
even an overflowing intermediate stays a pass), and ``/``/``//``/``%``
take nonzero literal divisors.

Generator pools: ints, floats, lists (exact lengths, int elements),
tuples (exact lengths, int elements), strs (exact byte lengths, ASCII
only), dicts (exact key sets over int/str keys), and funcs (DAG call
counts). ``in``/``is`` probes use compatible needle/container pairs
(``is`` only over the same tracked object, distinct tracked objects, or
singletons); ``enumerate``/``zip``/``reversed`` appear only as
``for``-loop iterables (printing one directly diverges: aython
materializes a list where CPython prints an iterator object);
``read_file`` targets data files the harness writes beside the sources
(ASCII content) plus a rare missing path (both abort
``FileNotFoundError``); ``argv`` reads use an emitted
``# mvp-argv:`` header with ``argv()[1:]``/``len``/safe indexes only
(``argv()[0]`` diverges: ELF path vs source path); ``exit`` is only
bare ``exit()``/``exit(0)`` as the final top-level statement.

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
from .judge import build_program, find_runtime, run_cpython, run_elf

log = logging.getLogger(__name__)

# Generation bounds. Small literals keep every arithmetic result inside
# i64 (no overflow possible); small loop bounds keep output short.
INT_LO = -20
INT_HI = 20
# Shift counts stay in this closed range: never negative (which would
# abort ValueError) and small enough that no left shift overflows i64.
SHIFT_LO = 0
SHIFT_HI = 5
MAX_LIST_LEN = 4
MAX_TUPLE_LEN = 4
MAX_LOOP = 5
MAX_STMTS = 6
MAX_NEST = 2
MAX_FUNCS = 2
MAX_PARAMS = 2
MAX_KWONLY = 2
# Float pool: finite small decimals only (no inf/nan literals). Every
# entry parses to a finite f64 and prints via the Ryu port byte-identical
# to CPython repr (verified with pass_float_edge.py plus a probe printing
# 1e400/-1e400/nan and 1e308*10.0).
FLOAT_LITERALS = ["0.0", "1.5", "-2.5", "3.25", "0.5", "-0.0", "2.0", "10.25", "-7.5", "0.1", "0.2"]
# Argv words for emitted ``# mvp-argv:`` headers (no spaces/quotes, so no
# shlex quoting is needed).
ARGV_WORDS = ["hello", "world", "foo", "bar", "x", "42"]
# Data files written beside the sources for ``read_file`` probes.
DATA_FILE_PREFIX = "fuzz_data_"
DATA_FILE_COUNT = 2
DATA_FILE_CONTENTS = ["hello\nworld\n", "abc 123\n"]
# Missing path exercising the FileNotFoundError path on both sides.
MISSING_PATH = "no_such_fuzz_file_xyz.txt"
# Exit statuses and kinds.
EXIT_OK = 0
# CPython traceback kind, e.g. "ZeroDivisionError: ..." on the last line.
TRACEBACK_KIND = re.compile(r"^(\w+)(Error|Warning|Exception)?", re.MULTILINE)
AYTHON_KIND = re.compile(r"aython: (\w+)")
KNOWN_DIVERGENCE = "OverflowError"


@dataclass
class FlexSig:
    """A generated flexible function signature with int defaults.

    Args:
        pos: Positional parameter names in order.
        defaults: Positional names carrying int defaults (trailing).
        vararg: Whether ``*args`` collects excess positionals.
        kwonly: Keyword-only parameter names in order.
        kwdefaults: Keyword-only names carrying int defaults.
        kwarg: Whether ``**kwargs`` collects unknown keywords.
        tag: Unique numeric tag scoping the ``*``/``**`` names.
    """

    pos: list[str] = field(default_factory=list)
    defaults: dict[str, int] = field(default_factory=dict)
    vararg: bool = False
    kwonly: list[str] = field(default_factory=list)
    kwdefaults: dict[str, int] = field(default_factory=dict)
    kwarg: bool = False
    tag: int = 0


@dataclass
class Env:
    """Names the generator may use, with tracked shapes.

    Args:
        ints: Variables known to hold ints.
        floats: Variables known to hold floats.
        lists: List variables mapped to their exact current length.
        tuples: Tuple variables mapped to their exact length.
        strs: String variables mapped to their exact byte length.
        dicts: Dict variables mapped to (length, set of present keys
            over int/str values).
        sets: Set variables mapped to their exact contents (small
            ints, bools, floats, None, and int tuples only, so every
            order-observable operation stays deterministic on both
            sides; strings are excluded because CPython randomizes
            their hashes per run).
        funcs: Defined functions mapped to flexible signatures.
    """

    ints: list[str] = field(default_factory=list)
    floats: list[str] = field(default_factory=list)
    lists: dict[str, int] = field(default_factory=dict)
    tuples: dict[str, int] = field(default_factory=dict)
    strs: dict[str, int] = field(default_factory=dict)
    dicts: dict[str, tuple[int, set]] = field(default_factory=dict)
    sets: dict[str, set] = field(default_factory=dict)
    funcs: dict[str, FlexSig] = field(default_factory=dict)


# ASCII-only pool for generated literals (non-ASCII is refused outright).
STR_LITERALS = ["hi", "hey", "abc", "x", "yo!", "a b", "", "q"]
# One-character literals for ``ord`` probes (tracked length-1 strings join
# in when available). All ASCII, so ``ord`` is exact on both sides.
ONE_CHAR_LITERALS = ["a", "Z", "0", " ", "!", "~", "9"]
# ``chr`` agreement region: 0-127 boxes an ASCII char exactly on both
# sides. 128+ diverges by design (documented ``OverflowError``), so the
# fuzzer never generates it.
CHR_LO = 0
CHR_HI = 127
# Admitted ``isinstance`` type names for probes (twin of the
# frontend/codegen tables: ``dict`` is excluded because class instances
# share its tag, so it refuses at compile time).
ISINSTANCE_NAMES = ["int", "bool", "float", "str", "list", "tuple", "set"]
# Exception kinds the fuzzer may raise or catch: the raisable runtime
# kinds except ``FileNotFoundError`` (file helpers abort it, but no
# generated ``raise`` names it, as before this slice).
TRY_KINDS = ["TypeError", "IndexError", "KeyError", "ValueError", "RuntimeError", "ZeroDivisionError", "OverflowError", "MemoryError", "RecursionError", "NotImplementedError"]
# Chance a generated ``try``-body ``raise`` spells a bound plain value
# (``raise x``) instead of a kind: the operand evaluates and aborts
# ``TypeError`` on both sides, caught or propagated identically.
RAISE_EXPR_CHANCE = 0.15
# Chance a generated program ends in an uncaught ``raise`` of a bound
# int: both sides abort ``TypeError`` (the ``both-abort`` bucket).
RAISE_UNCAUGHT_CHANCE = 0.08


def _clamped_span(lo: int, hi: int, length: int) -> int:
    """Compute the replaced span of ``a[lo:hi]`` under CPython clamping.

    Negatives shift by the length, out-of-range values clamp into
    ``[0, length]``, and an inverted span anchors at ``lo`` (pure
    insertion, span zero) — the same rule the ``list_slice_store``
    helper implements.

    Args:
        lo: Raw lower bound from the generated source.
        hi: Raw upper bound from the generated source.
        length: Exact current list length.

    Returns:
        The number of elements the assignment removes (zero for a
        pure insertion).
    """
    if lo < 0:
        lo += length
    if hi < 0:
        hi += length
    lo = min(max(lo, 0), length)
    hi = min(max(hi, 0), length)
    if hi < lo:
        hi = lo
    return hi - lo


class Fuzzer:
    """Seeded generator for terminating subset programs.

    Args:
        rng: Seeded random source; same seed replays the same stream.
        read_paths: Absolute data-file paths usable in ``read_file``.
        current_argv: Extra argv words for the program under
            construction (emitted via ``# mvp-argv:``); set per
            program by :meth:`program`.
    """

    def __init__(self, rng: random.Random, read_paths: list[str] | None = None) -> None:
        """Seed the generator.

        Args:
            rng: Random source controlling every choice below.
            read_paths: Data-file paths available to ``read_file``.

        Returns:
            Nothing; stores the stream, the paths, and a fresh counter.
        """
        self.rng = rng
        self.var_seq = 0
        self.read_paths: list[str] = list(read_paths or [])
        self.current_argv: list[str] = []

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

        Division and modulo take nonzero literal divisors; shifts take
        small literal counts (0-5, never negative) and power takes a small
        non-negative literal exponent (0-4), so only a tall power tower can
        still overflow (classified as the known divergence); everything else
        recurses with a depth cap. Values stay far inside i64, so no shift
        overflows and no ``OverflowError`` divergence can arise outside towers.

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
        if r.random() < 0.12:
            return f"(~{self.int_expr(env, depth - 1)})"
        op = r.choice(["+", "-", "*", "//", "%", "|", "&", "^", "<<", ">>", "**"])
        if op == "**":
            left = self.int_expr(env, depth - 1)
            right = str(r.randint(0, 4))
            return f"({left} ** {right})"
        left = self.int_expr(env, depth - 1)
        if op in ("//", "%"):
            right = str(r.choice([d for d in range(INT_LO, INT_HI + 1) if d != 0]))
        elif op in ("<<", ">>"):
            right = str(r.randint(SHIFT_LO, SHIFT_HI))
        else:
            right = self.int_expr(env, depth - 1)
        return f"({left} {op} {right})"

    def float_leaf(self, env: Env) -> str:
        """Render one float-valued leaf (literal or tracked float).

        Args:
            env: Names available for operands.

        Returns:
            Source text of a float literal or tracked float variable.
        """
        r = self.rng
        if env.floats and r.random() < 0.5:
            return r.choice(env.floats)
        return r.choice(FLOAT_LITERALS)

    def num_expr(self, env: Env, depth: int) -> str:
        """Render a small numeric expression mixing ints and floats.

        At least one float leaf or a ``/`` keeps some results float;
        ``/``/``//``/``%`` take nonzero literal divisors (int or float)
        so neither side aborts. Int operands stay inside i64 and float
        magnitudes stay small, so no inf/nan arises.

        Args:
            env: Names available for operands.
            depth: Remaining nesting budget; 0 forces a leaf.

        Returns:
            Source text of an int- or float-valued expression.
        """
        r = self.rng
        if depth <= 0:
            if r.random() < 0.5:
                return self.float_leaf(env)
            return self.int_expr(env, 0)
        roll = r.random()
        if roll < 0.35:
            return self.float_leaf(env)
        if roll < 0.55:
            return self.int_expr(env, 1)
        op = r.choice(["+", "-", "*", "/", "//", "%"])
        left = self.num_expr(env, depth - 1)
        if op in ("/", "//", "%"):
            right = r.choice(
                [str(d) for d in range(INT_LO, INT_HI + 1) if d != 0]
                + [f for f in FLOAT_LITERALS if float(f) != 0.0]
            )
        else:
            right = self.num_expr(env, depth - 1)
        return f"({left} {op} {right})"

    def float_expr(self, env: Env, depth: int) -> str:
        """Render an expression guaranteed float-valued.

        A float leaf, a ``/`` of ints, or a binary op with at least one
        float side all promote to float, so later reads stay in the
        float pool. Divisors are nonzero literals as in ``num_expr``.

        Args:
            env: Names available for operands.
            depth: Remaining nesting budget; 0 forces a float leaf.

        Returns:
            Source text of a float-valued expression.
        """
        r = self.rng
        if depth <= 0:
            return self.float_leaf(env)
        if r.random() < 0.4:
            return self.float_leaf(env)
        op = r.choice(["+", "-", "*", "/", "//", "%"])
        if op == "/":
            left = self.int_expr(env, 1)
            right = str(r.choice([d for d in range(INT_LO, INT_HI + 1) if d != 0]))
            return f"({left} {op} {right})"
        left_is_float = r.random() < 0.5
        if left_is_float:
            left = self.float_expr(env, depth - 1)
            right = self.num_expr(env, depth - 1)
        else:
            left = self.num_expr(env, depth - 1)
            right = self.float_expr(env, depth - 1)
        if op in ("//", "%"):
            right = r.choice([f for f in FLOAT_LITERALS if float(f) != 0.0])
            if r.random() < 0.5:
                right = str(r.choice([d for d in range(INT_LO, INT_HI + 1) if d != 0]))
        return f"({left} {op} {right})"

    def key_literal(self, key: int | str) -> str:
        """Render one dict-key literal.

        Args:
            key: Int or ASCII-str key value.

        Returns:
            Source text spelling the key.
        """
        return repr(key) if isinstance(key, str) else str(key)

    def fresh_key(self, keys: set, r: random.Random) -> int | str | None:
        """Pick one unused dict key from the int/str pools.

        Args:
            keys: Present keys to avoid.
            r: Random source for the choice.

        Returns:
            An unused int (0-19) or ASCII literal, or None when both
            pools are exhausted.
        """
        candidates: list[int | str] = [k for k in range(0, 20) if k not in keys]
        candidates += [s for s in STR_LITERALS if s not in keys]
        if not candidates:
            return None
        return r.choice(candidates)

    def cmp_test(self, env: Env) -> str:
        """Render a comparison (or ``not``-wrapped truthiness probe).

        With a small probability two tests are joined with ``and`` or
        ``or`` to exercise short-circuiting; operands are pure (no
        calls, no mutation), so skipping one is unobservable. With a
        smaller probability the test is a chained comparison instead
        (two or three legs, mixed operators), which ands the pairwise
        legs with single evaluation of each middle operand.

        Args:
            env: Names available for operands.

        Returns:
            Source text of a boolean-valued test.
        """
        if self.rng.random() < 0.20:
            chain = self._chain_test(env)
            if chain is not None:
                test = chain
                if self.rng.random() < 0.25:
                    other = self._cmp_atom(env)
                    return f"({test} {self.rng.choice(['and', 'or'])} {other})"
                return test
        test = self._cmp_atom(env)
        if self.rng.random() < 0.25:
            other = self._cmp_atom(env)
            return f"({test} {self.rng.choice(['and', 'or'])} {other})"
        return test

    def _chain_test(self, env: Env) -> str | None:
        """Render one chained comparison with two or three legs.

        Families mirror the sound single-leg probes: int or float
        ordering/equality chains, an ``in`` probe anchored with
        ``==``/``!=`` against a bool, and an ``is`` probe anchored the
        same way. A call through a tracked function sometimes sits in
        the middle of an equality chain so call operands (which the
        chain parking must evaluate exactly once) get coverage; every
        leg stays individually sound, so the chain can only pass or
        both-abort, never mismatch.

        Args:
            env: Names available for operands.

        Returns:
            Source text of a chained comparison, or None when no pool
            qualifies.
        """
        r = self.rng
        nlegs = 2 if r.random() < 0.7 else 3
        roll = r.random()
        if (env.ints or env.floats) and roll < 0.45:
            if env.floats and (not env.ints or r.random() < 0.5):
                pool: list[str] = list(env.floats) + list(FLOAT_LITERALS)
            else:
                pool = list(env.ints) + [str(r.randint(INT_LO, INT_HI))]
            ops = ["<", "<=", "==", "!=", ">", ">="]
            operands = [r.choice(pool) for _ in range(nlegs + 1)]
            if env.funcs and r.random() < 0.3:
                fname = r.choice(sorted(env.funcs))
                call = self.flex_call(env, fname, env.funcs[fname])
                operands[1] = call
                ops_pick = ["==", "=="]
                if nlegs == 3:
                    ops_pick.append(r.choice(ops))
            else:
                ops_pick = [r.choice(ops) for _ in range(nlegs)]
            text = operands[0]
            for i in range(nlegs):
                text += f" {ops_pick[i]} {operands[i + 1]}"
            return text
        if roll < 0.65:
            probe = self.in_probe(env)
            if probe is None:
                return None
            end = r.choice(["True", "False"])
            op = r.choice(["==", "!="])
            if nlegs == 3:
                return f"True == {probe} {op} {end}"
            return f"{probe} {op} {end}"
        probe = self.is_probe(env)
        if probe is None:
            return None
        end = r.choice(["True", "False", "None"])
        op = r.choice(["==", "!="])
        if nlegs == 3:
            return f"True == {probe} {op} {end}"
        return f"{probe} {op} {end}"

    def _cmp_atom(self, env: Env) -> str:
        """Render one comparison or truthiness probe for ``cmp_test``.

        Covers int/float ordering, str/tuple/dict equality, and sound
        ``in``/``is`` probes (compatible needle/container pairs; ``is``
        only over shared singletons or tracked objects).

        Args:
            env: Names available for operands.

        Returns:
            Source text of a single test with no top-level ``and``/``or``.
        """
        r = self.rng
        roll = r.random()
        if env.strs and roll < 0.10:
            a = r.choice(sorted(env.strs) + [repr(r.choice(STR_LITERALS))])
            b = r.choice(sorted(env.strs) + [repr(r.choice(STR_LITERALS))])
            return f"{a} {r.choice(['==', '!=', '<', '<=', '>', '>='])} {b}"
        if len(env.dicts) >= 2 and roll < 0.16:
            names = sorted(env.dicts)
            return f"{names[0]} {r.choice(['==', '!='])} {names[1]}"
        if len(env.sets) >= 2 and roll < 0.20:
            names = sorted(env.sets)
            return f"{names[0]} {r.choice(['==', '!=', '<', '<=', '>', '>='])} {names[1]}"
        if env.tuples and roll < 0.24:
            names = sorted(env.tuples)
            a = r.choice(names + [self.tuple_literal(env)])
            b = r.choice(names + [self.tuple_literal(env)])
            return f"{a} {r.choice(['==', '!=', '<', '<=', '>', '>='])} {b}"
        if (env.floats or env.ints) and roll < 0.55:
            # NOTE: ordering (<,<=,>,>=) of a float Name against an int
            # literal hits the raw-bound fast path (obj_*_imm), which
            # aborts TypeError on floats where CPython compares exactly
            # (e.g. x=1.5; x<2). Keep ordering float-vs-float so both
            # sides take the generic path; ==/!= take the generic path
            # for any mixed pair and stay sound.
            op = r.choice(['<', '<=', '==', '!=', '>', '>='])
            if op in ('<', '<=', '>', '>='):
                fpool: list[str] = list(env.floats) + list(FLOAT_LITERALS)
                a = r.choice(fpool)
                b = r.choice(fpool)
            else:
                pool: list[str] = list(env.ints) + list(env.floats)
                pool += [str(r.randint(INT_LO, INT_HI)), r.choice(FLOAT_LITERALS)]
                a = r.choice(pool)
                b = r.choice(pool)
            return f"{a} {op} {b}"
        if roll < 0.70:
            probe = self.in_probe(env)
            if probe is not None:
                return probe
        if roll < 0.80:
            probe = self.is_probe(env)
            if probe is not None:
                return probe
        if env.ints and r.random() < 0.7:
            a = r.choice(env.ints + [str(r.randint(INT_LO, INT_HI))])
            b = r.choice(env.ints + [str(r.randint(INT_LO, INT_HI))])
            return f"{a} {r.choice(['<', '<=', '==', '!=', '>', '>='])} {b}"
        pool2: list[str] = list(env.ints) + list(env.floats)
        v = r.choice(pool2) if pool2 else str(r.randint(0, 5))
        return f"not {v}" if r.random() < 0.5 else v

    def in_probe(self, env: Env) -> str | None:
        """Render one sound ``in``/``not in`` test, or None.

        Needles always match the container element type (ints/floats in
        numeric pools, strs in strs, int/str keys in dicts), so neither
        side aborts; presence is unimportant (True/False both pass).

        Args:
            env: Names available for operands.

        Returns:
            Source text of the membership test, or None when no pool
            qualifies.
        """
        r = self.rng
        options: list[str] = []
        if env.lists:
            options.append("list")
        if env.tuples:
            options.append("tuple")
        if env.strs:
            options.append("str")
        if env.dicts:
            options.append("dict")
        if env.sets:
            options.append("set")
        if r.random() < 0.3:
            options.append("range")
        if not options:
            return None
        kind = r.choice(options)
        op = r.choice(["in", "not in"])
        if kind == "list":
            name = r.choice(sorted(env.lists))
            needle = r.choice(
                (env.ints or [str(r.randint(INT_LO, INT_HI))])
                + (env.floats or [r.choice(FLOAT_LITERALS)])
            )
            return f"{needle} {op} {name}"
        if kind == "tuple":
            name = r.choice(sorted(env.tuples))
            needle = r.choice(
                (env.ints or [str(r.randint(INT_LO, INT_HI))])
                + (env.floats or [r.choice(FLOAT_LITERALS)])
            )
            return f"{needle} {op} {name}"
        if kind == "str":
            name = r.choice(sorted(env.strs))
            needle = r.choice(sorted(env.strs) + [repr(r.choice(STR_LITERALS))])
            return f"{needle} {op} {name}"
        if kind == "dict":
            name = r.choice(sorted(env.dicts))
            _, keys = env.dicts[name]
            pool: list[str] = [self.key_literal(k) for k in keys]
            pool += [str(r.randint(0, 19)), repr(r.choice(STR_LITERALS))]
            needle = r.choice(pool)
            return f"{needle} {op} {name}"
        if kind == "set":
            name = r.choice(sorted(env.sets))
            cur = env.sets[name]
            if cur and r.random() < 0.7:
                needle = self._set_text(r.choice(sorted(cur, key=repr)))
            else:
                needle, _ = self._set_value()
            return f"{needle} {op} {name}"
        lo = r.randint(0, 5)
        hi = lo + r.randint(0, 5)
        # NOTE: integral floats in ranges diverge (3.0 in range(0,5) is
        # True in CPython, False in aython), so range needles stay ints.
        needle = r.choice(env.ints or [str(r.randint(INT_LO, INT_HI))])
        return f"{needle} {op} range({lo}, {hi})"

    def is_probe(self, env: Env) -> str | None:
        """Render one sound ``is``/``is not`` test, or None.

        Only shared singletons (None/True/False/``()``) and tracked
        objects appear: the same name is always identical, distinct
        containers are never identical, so both sides agree.

        Args:
            env: Names available for operands.

        Returns:
            Source text of the identity test, or None when no pool
            qualifies.
        """
        r = self.rng
        op = r.choice(["is", "is not"])
        objs: list[str] = sorted(env.lists) + sorted(env.tuples) + sorted(env.sets)
        objs += sorted(env.dicts) + sorted(env.strs)
        roll = r.random()
        if objs and roll < 0.5:
            name = r.choice(objs)
            if r.random() < 0.5:
                return f"{name} {op} {name}"
            other = r.choice(objs + ["None", "True", "False", "()"])
            if other == name:
                other = "None"
            return f"{name} {op} {other}"
        return f"{r.choice(['None', 'True', 'False', '()'])} {op} {r.choice(['None', 'True', 'False', '()'])}"

    def tuple_literal(self, env: Env) -> str:
        """Render one fresh tuple display with int elements.

        Args:
            env: Names available for element expressions.

        Returns:
            Source text like ``(1, 2)``, ``(9,)``, or ``()``.
        """
        r = self.rng
        n = r.randint(0, MAX_TUPLE_LEN)
        if n == 0:
            return "()"
        elts = ", ".join(self.int_expr(env, 1) for _ in range(n))
        if n == 1:
            return f"({elts},)"
        return f"({elts})"

    def printable(self, env: Env) -> str:
        """Render one printable argument expression.

        ``enumerate``/``zip``/``reversed`` never appear here: aython
        materializes them as lists while CPython prints iterator
        objects, so printing one directly always mismatches.

        Args:
            env: Names available for operands.

        Returns:
            Source text of an int/float/bool/None/list/tuple/str/dict
            expression.
        """
        r = self.rng
        choices = ["int"]
        if env.floats or r.random() < 0.25:
            choices.append("float")
        if env.lists:
            choices.append("list")
        if env.tuples:
            choices.append("tuple")
        if env.strs or r.random() < 0.25:
            choices.append("str")
        if env.dicts:
            choices.append("dict")
        if env.sets:
            choices.append("set")
        if r.random() < 0.2:
            choices.append("const")
        if r.random() < 0.1:
            choices.append("range")
        kind = r.choice(choices)
        if kind == "float":
            if env.floats and r.random() < 0.7:
                return r.choice(env.floats)
            return self.float_expr(env, 1)
        if kind == "list":
            name = r.choice(sorted(env.lists))
            return name if r.random() < 0.7 else f"len({name})"
        if kind == "tuple":
            name = r.choice(sorted(env.tuples))
            return name if r.random() < 0.7 else f"len({name})"
        if kind == "str":
            if env.strs and r.random() < 0.7:
                name = r.choice(sorted(env.strs))
                return name if r.random() < 0.7 else f"len({name})"
            return repr(r.choice(STR_LITERALS))
        if kind == "dict":
            name = r.choice(sorted(env.dicts))
            return name if r.random() < 0.7 else f"len({name})"
        if kind == "set":
            name = r.choice(sorted(env.sets))
            return name if r.random() < 0.7 else f"len({name})"
        if kind == "range":
            lo = r.randint(0, 5)
            hi = lo + r.randint(0, 5)
            return f"range({lo}, {hi})"
        if kind == "const":
            return r.choice(["True", "False", "None"])
        if r.random() < 0.3 and (env.floats or env.ints):
            base = self.num_expr(env, 2)
        else:
            base = self.int_expr(env, 2)
        if r.random() < 0.15:
            other = self.int_expr(env, 1)
            return f"({base} {r.choice(['and', 'or'])} {other})"
        return base

    def stmt(self, env: Env, nest: int, in_loop: bool, scope: list[str] | None) -> list[str]:
        """Render 1+ lines for one random statement.

        Loop bodies skip ``if`` (the increment must stay unconditional)
        and function bodies are validated against their own scope.
        Classes are emitted only by :meth:`classop` (one base/subclass
        pair — or one two-base triple — per program, top level): no
        ``class`` statement,
        instantiation, or attribute access is ever emitted here (only
        builtin method calls on plain containers).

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
        kinds = ["assign", "fassign", "augassign", "print", "listop", "strop", "dictop", "tupleop", "builtinop", "comp", "io", "setop"]
        if nest > 0 and not in_loop:
            kinds.append("if")
            kinds.append("try")
        if nest > 0:
            kinds.append("while")
        kind = r.choice(kinds)
        if kind == "assign":
            return [self.assign(env, scope)]
        if kind == "fassign":
            return [self.fassign(env, scope)]
        if kind == "augassign":
            return self.augassign(env, scope)
        if kind == "print":
            args = ", ".join(self.printable(env) for _ in range(r.randint(1, 3)))
            return [f"print({args})"]
        if kind == "listop":
            return self.listop(env, scope)
        if kind == "strop":
            return self.strop(env, scope)
        if kind == "dictop":
            return self.dictop(env, scope)
        if kind == "setop":
            return self.setop(env, scope)
        if kind == "tupleop":
            return self.tupleop(env, scope)
        if kind == "builtinop":
            return self.builtinop(env)
        if kind == "comp":
            return self.compop(env, scope)
        if kind == "io":
            return self.iostmt(env, scope)
        if kind == "if":
            return self.if_stmt(env, nest, scope)
        if kind == "try":
            return self.try_stmt(env, nest, scope)
        return self.while_stmt(env, nest, scope)

    def assign(self, env: Env, scope: list[str] | None) -> str:
        """Render an int assignment, rebinding or defining a name.

        The value is generated before the target is registered, so a
        fresh name can never read itself (``v = v`` is a NameError in
        CPython and a refusal here). With a small probability the line
        is a multi-target chain (``a = b = <int>``): the value stays
        an int expression, so the sharing is unobservable (ints have
        value semantics — no aliasing the tracker must model, unlike a
        list RHS where a later mutation through one name would show
        through the other) while still exercising the once-only
        evaluation and the per-target incref path. Mutable aliasing
        stays in the corpus (``pass_assign_multi.py``) instead.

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
        if r.random() < 0.2:
            extra = self.fresh() if not env.ints or r.random() < 0.5 else r.choice(env.ints)
            if extra == target:
                extra = self.fresh()
            if extra not in env.ints:
                env.ints.append(extra)
                if scope is not None:
                    scope.append(extra)
            targets = [target, extra]
            if r.random() < 0.3:
                third = self.fresh()
                env.ints.append(third)
                if scope is not None:
                    scope.append(third)
                targets.append(third)
            return f"{' = '.join(targets)} = {value}"
        return f"{target} = {value}"

    def fassign(self, env: Env, scope: list[str] | None) -> str:
        """Render a float assignment, rebinding or defining a name.

        The value is guaranteed float-valued (float leaf, ``/`` of
        ints, or a mixed op with a float side), so later float reads
        stay sound.

        Args:
            env: Tracked names; the target is recorded as a float.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One assignment line.
        """
        r = self.rng
        if env.floats and r.random() < 0.5:
            target = r.choice(env.floats)
        else:
            target = self.fresh("f")
        value = self.float_expr(env, 2)
        if target not in env.floats:
            env.floats.append(target)
            if scope is not None:
                scope.append(target)
        if target in env.ints:
            env.ints.remove(target)
        return f"{target} = {value}"

    def augassign(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render an augmented assignment with exact operand types.

        ``x /= e`` always yields a float, so an int target migrates
        from the int pool to the float pool; every other op preserves
        its pool. Int ``//``/``%`` take nonzero int literals, bitops
        take int literals or int names (never bools, so no bool
        result), shifts take small literal counts (never negative),
        and float ``/``/``//``/``%`` take nonzero float literals, so
        neither side aborts and later reads stay sound.

        Args:
            env: Tracked names; int ``/=`` targets migrate to floats.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One augmented-assignment line.
        """
        r = self.rng
        if env.ints and (not env.floats or r.random() < 0.6):
            target = r.choice(env.ints)
            op = r.choice(["/", "//", "%", "&", "|", "^", "<<", ">>"])
            if op == "/":
                value = str(r.choice([d for d in range(INT_LO, INT_HI + 1) if d != 0]))
                env.ints.remove(target)
                env.floats.append(target)
            elif op in ("//", "%"):
                value = str(r.choice([d for d in range(INT_LO, INT_HI + 1) if d != 0]))
            elif op in ("<<", ">>"):
                value = str(r.randint(SHIFT_LO, SHIFT_HI))
            elif env.ints and r.random() < 0.5:
                value = r.choice(env.ints)
            else:
                value = str(r.randint(INT_LO, INT_HI))
            return [f"{target} {op}= {value}"]
        if env.floats:
            target = r.choice(env.floats)
            op = r.choice(["/", "//", "%"])
            value = r.choice([f for f in FLOAT_LITERALS if float(f) != 0.0])
            return [f"{target} {op}= {value}"]
        return [self.assign(env, scope)]

    def snapshot(self, env: Env) -> tuple[list[str], list[str], dict[str, int], dict[str, int], dict[str, int], dict[str, tuple[int, set]], dict[str, set]]:
        """Copy the readable pool for branch-local restoration.

        Args:
            env: Tracked names to snapshot.

        Returns:
            Independent copies of the int/float lists and shape maps.
        """
        return (
            list(env.ints),
            list(env.floats),
            dict(env.lists),
            dict(env.tuples),
            dict(env.strs),
            {k: (n, set(ks)) for k, (n, ks) in env.dicts.items()},
            {k: set(vs) for k, vs in env.sets.items()},
        )

    def restore(self, env: Env, snap: tuple[list[str], list[str], dict[str, int], dict[str, int], dict[str, int], dict[str, tuple[int, set]], dict[str, set]]) -> None:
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
        ints, floats, lists, tuples, strs, dicts, sets = snap
        env.ints[:] = ints
        env.floats[:] = floats
        env.lists.clear()
        env.lists.update(lists)
        env.tuples.clear()
        env.tuples.update(tuples)
        env.strs.clear()
        env.strs.update(strs)
        env.dicts.clear()
        env.dicts.update({k: (n, set(ks)) for k, (n, ks) in dicts.items()})
        env.sets.clear()
        env.sets.update({k: set(vs) for k, vs in sets.items()})

    def listop(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render a list display, append, store, slice store, load, pop, remove, extend, del, or length print.

        Lengths are tracked exactly (no aliasing generated), so every
        index is in range. ``remove`` always targets a present element
        via ``a[0]``; ``extend`` only uses iterables of known length so
        the new length stays exact. Slice stores and slice deletions
        clamp like CPython (negatives shift by the length,
        out-of-range clamps, an inverted span anchors at ``lo``), so
        the new length is exact: ``len - span + rhs_len``.

        Args:
            env: Tracked names with exact list lengths; updated in place.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One or two source lines.
        """
        r = self.rng
        if not env.lists or r.random() < 0.35:
            name = self.fresh("a")
            n = r.randint(0, MAX_LIST_LEN)
            env.lists[name] = n
            if scope is not None:
                scope.append(name)
            elts = ", ".join(self.int_expr(env, 1) for _ in range(n))
            lines = [f"{name} = [{elts}]"]
            if r.random() < 0.3:
                # Fresh lists have exact known lengths, so an immediate
                # splice stays exactly tracked while giving the new
                # paths volume (existing-list calls are rare: programs
                # are short and split across twelve statement kinds).
                lo = r.randint(-2, n + 1)
                hi = r.randint(-2, n + 1)
                span = _clamped_span(lo, hi, n)
                if r.random() < 0.5:
                    rhs, rhs_len = self._slicestore_rhs(env, name)
                    env.lists[name] = n - span + rhs_len
                    lines.append(f"{name}[{lo}:{hi}] = {rhs}")
                else:
                    env.lists[name] = n - span
                    lines.append(f"del {name}[{lo}:{hi}]")
            return lines
        name = r.choice(sorted(env.lists))
        if r.random() < 0.3:
            # Dedicated slice-op share: programs are short and split
            # across twelve statement kinds, so a plain op-table slot
            # would starve the new splice paths of coverage.
            length = env.lists[name]
            lo = r.randint(-2, length + 1)
            hi = r.randint(-2, length + 1)
            span = _clamped_span(lo, hi, length)
            if r.random() < 0.5:
                rhs, rhs_len = self._slicestore_rhs(env, name)
                env.lists[name] = length - span + rhs_len
                return [f"{name}[{lo}:{hi}] = {rhs}"]
            env.lists[name] = length - span
            return [f"del {name}[{lo}:{hi}]"]
        op = r.choice(["append", "store", "slicestore", "slicedel", "load", "len", "pop", "remove", "extend", "del"])
        if op == "slicestore":
            length = env.lists[name]
            lo = r.randint(-2, length + 1)
            hi = r.randint(-2, length + 1)
            span = _clamped_span(lo, hi, length)
            rhs, rhs_len = self._slicestore_rhs(env, name)
            env.lists[name] = length - span + rhs_len
            return [f"{name}[{lo}:{hi}] = {rhs}"]
        if op == "slicedel":
            length = env.lists[name]
            lo = r.randint(-2, length + 1)
            hi = r.randint(-2, length + 1)
            env.lists[name] = length - _clamped_span(lo, hi, length)
            return [f"del {name}[{lo}:{hi}]"]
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
        if op == "pop" and env.lists[name] > 0:
            env.lists[name] -= 1
            if r.random() < 0.5:
                return [f"print({name}.pop())"]
            idx = r.randrange(env.lists[name] + 1)
            if r.random() < 0.25:
                idx -= (env.lists[name] + 1)
            return [f"print({name}.pop({idx}))"]
        if op == "remove" and env.lists[name] > 0:
            env.lists[name] -= 1
            return [f"{name}.remove({name}[0])"]
        if op == "extend":
            choice = r.random()
            if choice < 0.4:
                n = r.randint(0, MAX_LIST_LEN)
                env.lists[name] += n
                elts = ", ".join(self.int_expr(env, 1) for _ in range(n))
                return [f"{name}.extend([{elts}])"]
            if choice < 0.6 and env.strs:
                other = r.choice(sorted(env.strs))
                env.lists[name] += env.strs[other]
                return [f"{name}.extend({other})"]
            if choice < 0.75:
                lo = r.randint(0, 5)
                hi = lo + r.randint(0, MAX_LIST_LEN)
                env.lists[name] += max(hi - lo, 0)
                return [f"{name}.extend(range({lo}, {hi}))"]
            if env.lists and len(env.lists) >= 1:
                other = r.choice(sorted(n for n in env.lists if n != name) or [name])
                if other != name:
                    env.lists[name] += env.lists[other]
                    return [f"{name}.extend({other})"]
                n = r.randint(0, 2)
                env.lists[name] += n
                elts = ", ".join(self.int_expr(env, 1) for _ in range(n))
                return [f"{name}.extend([{elts}])"]
            return [f"print(len({name}))"]
        if op == "del" and env.lists[name] > 0:
            idx = r.randrange(env.lists[name])
            env.lists[name] -= 1
            return [f"del {name}[{idx}]"]
        return [f"print(len({name}))"]

    def _slicestore_rhs(self, env: Env, name: str) -> tuple[str, int]:
        """Render a slice-store right-hand side of exactly known length.

        Candidates mirror the ``list_extend`` iterable kinds: a fresh
        int display, another tracked list (or the target itself, which
        exercises the helper's snapshot-then-splice aliasing path),
        a tracked tuple, a tracked string (chars), a small range, a
        tracked dict (keys), or a tracked int set (table order matches
        CPython for non-string members, as the set corpus pins). The
        environment is never modified: displays are fresh and every
        named iterable keeps its tracked shape.

        Args:
            env: Names available for operands.
            name: Slice-store target (may appear as its own RHS).

        Returns:
            Source text of the iterable plus its exact length.
        """
        r = self.rng
        pools: list[tuple[str, int]] = []
        pools.append(("display", 0))
        for other, length in sorted(env.lists.items()):
            pools.append((f"list:{other}", length))
        for other, length in sorted(env.tuples.items()):
            pools.append((f"tuple:{other}", length))
        for other, length in sorted(env.strs.items()):
            pools.append((f"str:{other}", length))
        for other, (length, _keys) in sorted(env.dicts.items()):
            pools.append((f"dict:{other}", length))
        for other, contents in sorted(env.sets.items()):
            pools.append((f"set:{other}", len(contents)))
        pools.append(("range", 0))
        kind, known = r.choice(pools)
        if kind == "display":
            n = r.randint(0, MAX_LIST_LEN)
            elts = ", ".join(self.int_expr(env, 1) for _ in range(n))
            return f"[{elts}]", n
        if kind == "range":
            lo = r.randint(0, 5)
            hi = lo + r.randint(0, MAX_LIST_LEN)
            return f"range({lo}, {hi})", hi - lo
        other = kind.split(":", 1)[1]
        return other, known

    def strop(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render a str display, concat, repeat, index, slice, compare, or method probe.

        Lengths are tracked exactly (no aliasing generated). Slices
        always succeed (clamped), so only plain indexing needs a
        nonempty string. Method results are printed, never assigned, so
        no length tracking is needed for them.

        Args:
            env: Tracked names with exact string lengths; updated in place.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One or two source lines.
        """
        r = self.rng
        if not env.strs or r.random() < 0.3:
            name = self.fresh("s")
            lit = r.choice(STR_LITERALS)
            env.strs[name] = len(lit)
            if scope is not None:
                scope.append(name)
            return [f"{name} = {lit!r}"]
        name = r.choice(sorted(env.strs))
        op = r.choice(["concat", "repeat", "index", "slice", "len", "eq", "split", "join", "find", "replace", "strip", "lstrip", "rstrip", "upper", "lower", "starts", "ends", "splitlines", "count"])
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
            if r.random() < 0.25:
                idx -= env.strs[name]
            return [f"print({name}[{idx}])"]
        if op == "slice":
            n = env.strs[name]
            a = r.randint(-2, n + 1)
            b = r.randint(-2, n + 1)
            step = r.choice([None, None, 1, -1, 2])
            if step is None:
                return [f"print({name}[{a}:{b}])"]
            return [f"print({name}[{a}:{b}:{step}])"]
        if op == "eq":
            other = r.choice(sorted(env.strs) + [repr(r.choice(STR_LITERALS))])
            return [f"print(({name} == {other}))"]
        if op == "split":
            if r.random() < 0.5:
                return [f"print({name}.split())"]
            sep = r.choice([",", " ", "a", "hi"])
            return [f"print({name}.split({sep!r}))"]
        if op == "join":
            parts: list[str] = sorted(env.strs)
            if len(parts) >= 1 and r.random() < 0.7:
                chosen = r.sample(parts, min(len(parts), r.randint(1, 3)))
                return [f"print({name}.join([{', '.join(chosen)}]))"]
            lits = ", ".join(repr(r.choice(STR_LITERALS)) for _ in range(r.randint(1, 3)))
            return [f"print({name}.join([{lits}]))"]
        if op == "find":
            sub = r.choice(STR_LITERALS + [name] if name in env.strs else STR_LITERALS)
            sub_lit = repr(sub) if sub in STR_LITERALS or sub == name else repr(r.choice(STR_LITERALS))
            if sub == name:
                sub_lit = name
            form = r.random()
            if form < 0.4:
                return [f"print({name}.find({sub_lit}))"]
            start = r.randint(-3, env.strs[name] + 1)
            if form < 0.7:
                return [f"print({name}.find({sub_lit}, {start}))"]
            end = r.randint(-3, env.strs[name] + 1)
            return [f"print({name}.find({sub_lit}, {start}, {end}))"]
        if op == "replace":
            old = repr(r.choice(STR_LITERALS))
            new = repr(r.choice(STR_LITERALS))
            if r.random() < 0.5:
                return [f"print({name}.replace({old}, {new}))"]
            count = r.randint(0, 2)
            return [f"print({name}.replace({old}, {new}, {count}))"]
        if op == "strip":
            if r.random() < 0.5:
                return [f"print({name}.strip())"]
            chars = repr(r.choice(STR_LITERALS))
            return [f"print({name}.strip({chars}))"]
        if op == "lstrip":
            if r.random() < 0.5:
                return [f"print({name}.lstrip())"]
            chars = repr(r.choice(STR_LITERALS))
            return [f"print({name}.lstrip({chars}))"]
        if op == "rstrip":
            if r.random() < 0.5:
                return [f"print({name}.rstrip())"]
            chars = repr(r.choice(STR_LITERALS))
            return [f"print({name}.rstrip({chars}))"]
        if op == "upper":
            return [f"print({name}.upper())"]
        if op == "lower":
            return [f"print({name}.lower())"]
        if op == "starts":
            other = r.choice(sorted(env.strs) + [repr(r.choice(STR_LITERALS))])
            return [f"print({name}.startswith({other}))"]
        if op == "ends":
            other = r.choice(sorted(env.strs) + [repr(r.choice(STR_LITERALS))])
            return [f"print({name}.endswith({other}))"]
        if op == "splitlines":
            return [f"print({name}.splitlines())"]
        if op == "count":
            sub = repr(r.choice(STR_LITERALS))
            return [f"print({name}.count({sub}))"]
        return [f"print(len({name}))"]

    def dictop(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render a dict display, store, lookup, method, del, or length print.

        Keys are ints/strs tracked exactly, so present-key lookups always
        hit; missing-key probes only use ``get`` with a default (no
        abort). Values stay ints, keeping the int pool sound.

        Args:
            env: Tracked names with exact key sets; updated in place.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One or two source lines.
        """
        r = self.rng
        if not env.dicts or r.random() < 0.3:
            name = self.fresh("d")
            use_str = r.random() < 0.5
            if use_str:
                keys: list[int | str] = r.sample(STR_LITERALS, r.randint(0, min(3, len(STR_LITERALS))))
            else:
                keys = r.sample(range(0, 20), r.randint(0, 3))
            if r.random() < 0.25 and keys:
                mixed_extra = self.fresh_key(set(keys), r)
                if mixed_extra is not None:
                    keys = list(keys) + [mixed_extra]
            env.dicts[name] = (len(keys), set(keys))
            if scope is not None:
                scope.append(name)
            pairs = ", ".join(f"{self.key_literal(k)}: {self.int_expr(env, 1)}" for k in keys)
            return [f"{name} = {{{pairs}}}"]
        name = r.choice(sorted(env.dicts))
        length, keys = env.dicts[name]
        op = r.choice(["store_new", "store_old", "get", "get_default", "len", "eq", "pop", "setdefault", "keys", "values", "items", "update", "del"])
        if op == "store_new":
            fresh = self.fresh_key(keys, r)
            if fresh is None:
                op = "len"
            else:
                keys.add(fresh)
                env.dicts[name] = (len(keys), keys)
                return [f"{name}[{self.key_literal(fresh)}] = {self.int_expr(env, 1)}"]
        if op == "store_old" and keys:
            k = r.choice(sorted(keys, key=repr))
            return [f"{name}[{self.key_literal(k)}] = {self.int_expr(env, 1)}"]
        if op == "get" and keys:
            k = r.choice(sorted(keys, key=repr))
            return [f"print({name}.get({self.key_literal(k)}))"]
        if op == "get_default":
            if keys and r.random() < 0.7:
                k = r.choice(sorted(keys, key=repr))
                default = self.int_expr(env, 1)
                return [f"print({name}.get({self.key_literal(k)}, {default}))"]
            missing = self.fresh_key(keys, r)
            if missing is None:
                return [f"print(len({name}))"]
            default = self.int_expr(env, 1)
            return [f"print({name}.get({self.key_literal(missing)}, {default}))"]
        if op == "pop" and keys:
            k = r.choice(sorted(keys, key=repr))
            if r.random() < 0.7:
                keys.discard(k)
                env.dicts[name] = (len(keys), keys)
                return [f"print({name}.pop({self.key_literal(k)}))"]
            default = self.int_expr(env, 1)
            keys.discard(k)
            env.dicts[name] = (len(keys), keys)
            return [f"print({name}.pop({self.key_literal(k)}, {default}))"]
        if op == "setdefault":
            fresh = self.fresh_key(keys, r)
            if fresh is not None and r.random() < 0.5:
                keys.add(fresh)
                env.dicts[name] = (len(keys), keys)
                default = self.int_expr(env, 1)
                return [f"print({name}.setdefault({self.key_literal(fresh)}, {default}))"]
            if keys:
                k = r.choice(sorted(keys, key=repr))
                return [f"print({name}.setdefault({self.key_literal(k)}))"]
            return [f"print(len({name}))"]
        if op == "keys":
            return [f"print(len({name}.keys()))"]
        if op == "values":
            return [f"print(len({name}.values()))"]
        if op == "items":
            return [f"print(len({name}.items()))"]
        if op == "update" and env.dicts:
            others = [n for n in env.dicts if n != name]
            if others and r.random() < 0.7:
                other = r.choice(sorted(others))
                _, okeys = env.dicts[other]
                keys.update(okeys)
                env.dicts[name] = (len(keys), keys)
                return [f"{name}.update({other})"]
            fresh_keys = r.sample(range(0, 20), r.randint(0, 2))
            for fk in fresh_keys:
                keys.add(fk)
            env.dicts[name] = (len(keys), keys)
            pairs = ", ".join(f"{fk}: {self.int_expr(env, 1)}" for fk in fresh_keys)
            return [f"{name}.update({{{pairs}}})"]
        if op == "del" and keys:
            k = r.choice(sorted(keys, key=repr))
            keys.discard(k)
            env.dicts[name] = (len(keys), keys)
            return [f"del {name}[{self.key_literal(k)}]"]
        if op == "eq" and len(env.dicts) >= 2:
            other = r.choice(sorted(n for n in env.dicts if n != name))
            return [f"print(({name} == {other}))"]
        return [f"print(len({name}))"]

    def tupleop(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render a tuple display, index, slice, concat, repeat, or compare.

        Tuples are immutable with int elements, so every index is in
        range and ``+``/``*`` stay homogeneous. Lengths are exact.

        Args:
            env: Tracked names with exact tuple lengths; updated in place.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One or two source lines.
        """
        r = self.rng
        if not env.tuples or r.random() < 0.4:
            name = self.fresh("t")
            n = r.randint(0, MAX_TUPLE_LEN)
            env.tuples[name] = n
            if scope is not None:
                scope.append(name)
            if n == 0:
                return [f"{name} = ()"]
            elts = ", ".join(self.int_expr(env, 1) for _ in range(n))
            if n == 1:
                return [f"{name} = ({elts},)"]
            return [f"{name} = ({elts})"]
        name = r.choice(sorted(env.tuples))
        length = env.tuples[name]
        op = r.choice(["len", "index", "load", "slice", "eq", "add", "mul", "in"])
        if op == "index" and length > 0:
            idx = r.randrange(length)
            if r.random() < 0.25:
                idx -= length
            return [f"print({name}[{idx}])"]
        if op == "load" and length > 0:
            idx = r.randrange(length)
            tmp = self.fresh()
            env.ints.append(tmp)
            if scope is not None:
                scope.append(tmp)
            return [f"{tmp} = {name}[{idx}]"]
        if op == "slice":
            a = r.randint(-2, length + 1)
            b = r.randint(-2, length + 1)
            step = r.choice([None, 1, -1, 2])
            if step is None:
                return [f"print({name}[{a}:{b}])"]
            return [f"print({name}[{a}:{b}:{step}])"]
        if op == "eq" and env.tuples:
            other = r.choice(sorted(env.tuples) + [self.tuple_literal(env)])
            return [f"print(({name} == {other}))"]
        if op == "add":
            extra = self.tuple_literal(env)
            return [f"print({name} + {extra})"]
        if op == "mul":
            k = r.randint(0, 3)
            return [f"print({name} * {k})"]
        if op == "in":
            needle = r.choice(
                (env.ints or [str(r.randint(INT_LO, INT_HI))])
                + (env.floats or [r.choice(FLOAT_LITERALS)])
            )
            neg = "not in" if r.random() < 0.5 else "in"
            return [f"print(({needle} {neg} {name}))"]
        return [f"print(len({name}))"]

    def _set_text(self, value: object) -> str:
        """Render a tracked set element back to source text.

        Args:
            value: An int, bool, float, None, or tuple thereof, drawn
                from the generator pool below.

        Returns:
            Source spelling of the value (``1e400`` for infinity, which
            has no ``repr`` literal spelling).
        """
        if value is True:
            return "True"
        if value is False:
            return "False"
        if value is None:
            return "None"
        if isinstance(value, float):
            if value == float("inf"):
                return "1e400"
            if value == float("-inf"):
                return "-1e400"
            return repr(value)
        if isinstance(value, tuple):
            inner = ", ".join(self._set_text(item) for item in value)
            return f"({inner},)" if len(value) == 1 else f"({inner})"
        return str(value)

    def _set_value(self) -> tuple[str, object]:
        """Draw one random set element as (source text, value).

        The pool stays inside deterministic-hash types (ints, bools, a
        few floats, None, small int tuples), so every order-observable
        operation matches CPython exactly. Strings are excluded: their
        hashes are randomized per CPython run.

        Returns:
            The element spelling plus its Python value for tracking.
        """
        r = self.rng
        pick = r.random()
        if pick < 0.6:
            value: object = r.randint(-5, 20)
        elif pick < 0.7:
            value = r.choice([True, False])
        elif pick < 0.8:
            value = r.choice([1.5, -2.5, 0.5, float("inf")])
        elif pick < 0.85:
            value = None
        else:
            value = (r.randint(0, 5), r.randint(0, 5))
        return self._set_text(value), value

    def _set_ints_only(self, values: set) -> bool:
        """Decide whether every member is int-like (int or bool).

        ``sorted``/``min``/``max``/``sum`` are only generated over such
        sets, keeping the results (and their kinds) obviously sound;
        floats and tuples still get ``print``/``in``/``len`` coverage.

        Args:
            values: Tracked contents of one set variable.

        Returns:
            True when every member is an int or a bool.
        """
        return all(type(v) is int or type(v) is bool for v in values)

    def setop(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render a set display, mutation, query, or derived set.

        Membership is tracked exactly with a real Python set, so every
        ``in``/``==``/subset verdict, length, and pop target is known.
        ``pop`` only fires on singletons (the result is deterministic
        there and the statement form drops it); ``remove`` only fires on
        present members, while ``discard`` takes anything. Derived sets
        (difference, union, intersection, symmetric difference via
        operators or methods, all with set operands only so tracking
        stays exact) assign fresh tracked sets; ``update`` and the other
        in-place updates mutate in place; ``clear`` empties; ``copy``
        and ``set(...)`` build fresh tracked sets. Order-observable
        output (``print``
        of the set itself) only ever covers deterministic-hash members.

        Args:
            env: Tracked names with exact set contents; updated in place.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One or two source lines.
        """
        r = self.rng
        if not env.sets or r.random() < 0.4:
            name = self.fresh("e")
            vals = [self._set_value() for _ in range(r.randint(0, 4))]
            env.sets[name] = {value for _, value in vals}
            if scope is not None:
                scope.append(name)
            elts = ", ".join(text for text, _ in vals)
            # `{}` is a dict display, never a set: spell an empty set as
            # a difference instead, so the value always has set type.
            return [f"{name} = {{{elts}}}" if elts else f"{name} = {{0}} - {{0}}"]
        name = r.choice(sorted(env.sets))
        cur = env.sets[name]
        choices = ["add", "discard", "remove", "pop", "len", "contains", "eq", "subset", "diff", "unionop", "isectop", "symdiffop", "union", "isect", "sdiff", "ssymdiff", "update", "issub", "issuper", "clear", "copy", "isdisjoint", "diffupdate", "isectupdate", "symdiffupdate", "setctor", "print"]
        if cur and self._set_ints_only(cur):
            choices += ["sorted", "minmax", "sum"]
        op = r.choice(choices)
        if op == "add":
            text, value = self._set_value()
            cur.add(value)
            return [f"{name}.add({text})"]
        if op == "discard":
            if cur and r.random() < 0.7:
                value = r.choice(sorted(cur, key=repr))
            else:
                _, value = self._set_value()
            cur.discard(value)
            return [f"{name}.discard({self._set_text(value)})"]
        if op == "remove" and cur:
            value = r.choice(sorted(cur, key=repr))
            cur.remove(value)
            return [f"{name}.remove({self._set_text(value)})"]
        if op == "pop" and len(cur) == 1:
            cur.pop()
            return [f"{name}.pop()"]
        if op == "contains":
            if cur and r.random() < 0.7:
                value = r.choice(sorted(cur, key=repr))
            else:
                _, value = self._set_value()
            probe = r.choice(["in", "not in"])
            return [f"print(({self._set_text(value)} {probe} {name}))"]
        if op == "eq" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            return [f"print(({name} {r.choice(['==', '!='])} {other}))"]
        if op == "subset" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            return [f"print(({name} {r.choice(['<', '<=', '>', '>='])} {other}))"]
        if op == "diff" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            fresh = self.fresh("e")
            env.sets[fresh] = set(cur) - env.sets[other]
            if scope is not None:
                scope.append(fresh)
            return [f"{fresh} = {name} - {other}"]
        if op == "unionop" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            fresh = self.fresh("e")
            env.sets[fresh] = set(cur) | env.sets[other]
            if scope is not None:
                scope.append(fresh)
            return [f"{fresh} = {name} | {other}"]
        if op == "isectop" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            fresh = self.fresh("e")
            env.sets[fresh] = set(cur) & env.sets[other]
            if scope is not None:
                scope.append(fresh)
            return [f"{fresh} = {name} & {other}"]
        if op == "symdiffop" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            fresh = self.fresh("e")
            env.sets[fresh] = set(cur) ^ env.sets[other]
            if scope is not None:
                scope.append(fresh)
            return [f"{fresh} = {name} ^ {other}"]
        if op == "union" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            fresh = self.fresh("e")
            env.sets[fresh] = set(cur) | env.sets[other]
            if scope is not None:
                scope.append(fresh)
            return [f"{fresh} = {name}.union({other})"]
        if op == "isect" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            fresh = self.fresh("e")
            env.sets[fresh] = set(cur) & env.sets[other]
            if scope is not None:
                scope.append(fresh)
            return [f"{fresh} = {name}.intersection({other})"]
        if op == "sdiff" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            fresh = self.fresh("e")
            env.sets[fresh] = set(cur) - env.sets[other]
            if scope is not None:
                scope.append(fresh)
            return [f"{fresh} = {name}.difference({other})"]
        if op == "ssymdiff" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            fresh = self.fresh("e")
            env.sets[fresh] = set(cur) ^ env.sets[other]
            if scope is not None:
                scope.append(fresh)
            return [f"{fresh} = {name}.symmetric_difference({other})"]
        if op == "update" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            cur.update(env.sets[other])
            return [f"{name}.update({other})"]
        if op == "issub" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            return [f"print(({name}.issubset({other})))"]
        if op == "issuper" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            return [f"print(({name}.issuperset({other})))"]
        if op == "clear":
            cur.clear()
            return [f"{name}.clear()"]
        if op == "copy":
            fresh = self.fresh("e")
            env.sets[fresh] = set(cur)
            if scope is not None:
                scope.append(fresh)
            return [f"{fresh} = {name}.copy()"]
        if op == "isdisjoint" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            return [f"print(({name}.isdisjoint({other})))"]
        if op == "diffupdate" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            cur.difference_update(env.sets[other])
            return [f"{name}.difference_update({other})"]
        if op == "isectupdate" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            cur.intersection_update(env.sets[other])
            return [f"{name}.intersection_update({other})"]
        if op == "symdiffupdate" and len(env.sets) >= 2:
            other = r.choice(sorted(n for n in env.sets if n != name))
            cur.symmetric_difference_update(env.sets[other])
            return [f"{name}.symmetric_difference_update({other})"]
        if op == "setctor":
            fresh = self.fresh("e")
            if scope is not None:
                scope.append(fresh)
            if not env.sets or r.random() < 0.4:
                env.sets[fresh] = set()
                return [f"{fresh} = set()"]
            other = r.choice(sorted(env.sets))
            env.sets[fresh] = set(env.sets[other])
            return [f"{fresh} = set({other})"]
        if op == "print":
            return [f"print({name})"]
        if op == "sorted":
            return [f"print(sorted({name}))"]
        if op == "minmax":
            return [f"print({r.choice(['min', 'max'])}({name}))"]
        if op == "sum":
            return [f"print(sum({name}))"]
        return [f"print(len({name}))"]

    def sound_iterable(self, env: Env) -> tuple[str, str]:
        """Render one small bounded iterable with its element kind.

        Fresh anonymous displays keep ``for`` targets and comprehension
        variables sound without touching tracked pools; tracked pools
        are reused when their element types are known (int lists,
        int tuples, strs, int/str dicts, ranges).

        Args:
            env: Names available for operands.

        Returns:
            ``(source, element_kind)`` where kind is ``"int"``,
            ``"str"``, or ``"mixed"`` (dict keys may mix int/str).
        """
        r = self.rng
        options = ["fresh_list", "fresh_str", "fresh_range"]
        if env.lists:
            options.append("list")
        if env.tuples:
            options.append("tuple")
        if env.strs:
            options.append("str")
        if env.dicts:
            options.append("dict")
        kind = r.choice(options)
        if kind == "fresh_list":
            elts = ", ".join(self.int_expr(env, 1) for _ in range(r.randint(0, MAX_LIST_LEN)))
            return f"[{elts}]", "int"
        if kind == "fresh_str":
            return repr(r.choice(STR_LITERALS)), "str"
        if kind == "fresh_range":
            lo = r.randint(0, 5)
            hi = lo + r.randint(0, MAX_LOOP)
            step = r.choice([1, 1, 2])
            if step == 1:
                return f"range({lo}, {hi})", "int"
            return f"range({lo}, {hi}, {step})", "int"
        if kind == "list":
            return r.choice(sorted(env.lists)), "int"
        if kind == "tuple":
            return r.choice(sorted(env.tuples)), "int"
        if kind == "str":
            return r.choice(sorted(env.strs)), "str"
        name = r.choice(sorted(env.dicts))
        return name, "mixed"

    def builtinop(self, env: Env) -> list[str]:
        """Render one everyday-builtin probe with sound args.

        ``sorted``/``min``/``max``/``sum`` take homogeneous small pools
        (mixed incomparables would both abort ``TypeError``, still a
        pass, but homogeneous keeps the pass rate high); ``abs`` takes
        an int/float; empty ``min``/``max`` (both abort ``ValueError``)
        appear rarely. ``enumerate``/``zip``/``reversed`` never print
        directly (that diverges) — they only feed ``for`` loops.
        ``chr`` takes an int in the 0-127 agreement region only (128+
        diverges by design and is never generated); ``ord`` takes a
        single-character str (a fresh literal or a tracked length-1
        string); ``isinstance`` takes any tracked value (plus
        ``True``/``False``/``None``) with an admitted type name, a flat
        tuple thereof, or the empty tuple — all exact on both sides;
        ``repr`` spells any tracked value or nested literal container
        (sets hold ints/bools only, like the tracked-set rule, so table
        order stays deterministic) and rarely emits a cyclic trio
        (list/dict self-reference or tuple-indirect cycle) under fresh
        untracked names, so later statements can never print the cycle
        raw — only through ``repr``, which terminates with markers.

        Args:
            env: Names available for operands.

        Returns:
            One source line printing the builtin result (or, for cyclic
            ``repr``, the build plus mutation plus print lines).
        """
        r = self.rng
        op = r.choice(["sorted", "min", "max", "sum", "abs", "chr", "ord", "isinstance", "repr"])
        if op == "repr":
            return self.repr_probe(env)
        if op == "chr":
            return [f"print(chr({r.randint(CHR_LO, CHR_HI)}))"]
        if op == "ord":
            return [f"print(ord({self.one_char_str(env)}))"]
        if op == "isinstance":
            return [f"print(isinstance({self.isinstance_value(env)}, {self.isinstance_types()}))"]
        if op == "abs":
            pool: list[str] = list(env.ints) + list(env.floats)
            if pool and r.random() < 0.7:
                arg = r.choice(pool)
            elif env.floats and r.random() < 0.5:
                arg = self.float_expr(env, 1)
            else:
                arg = self.int_expr(env, 2)
            return [f"print(abs({arg}))"]
        if op == "sum":
            choices: list[str] = []
            if env.lists:
                choices.append(r.choice(sorted(env.lists)))
            if env.tuples:
                choices.append(r.choice(sorted(env.tuples)))
            n = r.randint(0, MAX_LIST_LEN)
            elts = ", ".join(self.int_expr(env, 1) for _ in range(n))
            choices.append(f"[{elts}]")
            lo = r.randint(0, 5)
            hi = lo + r.randint(0, MAX_LIST_LEN)
            choices.append(f"range({lo}, {hi})")
            arg = r.choice(choices)
            if r.random() < 0.3:
                start = r.choice(env.ints + [str(r.randint(0, 10))]) if env.ints else str(r.randint(0, 10))
                return [f"print(sum({arg}, {start}))"]
            return [f"print(sum({arg}))"]
        iterables: list[str] = []
        if env.lists:
            iterables.append(r.choice(sorted(env.lists)))
        if env.tuples:
            iterables.append(r.choice(sorted(env.tuples)))
        if env.strs and op in ("sorted", "min", "max"):
            iterables.append(r.choice(sorted(env.strs)))
        if env.dicts:
            iterables.append(r.choice(sorted(env.dicts)))
        n = r.randint(0, MAX_LIST_LEN)
        if op == "sorted" and r.random() < 0.3:
            elts = ", ".join(repr(r.choice(STR_LITERALS)) for _ in range(n))
            iterables.append(f"[{elts}]")
        else:
            elts = ", ".join(self.int_expr(env, 1) for _ in range(n))
            iterables.append(f"[{elts}]")
        if op == "sorted":
            lo = r.randint(0, 5)
            hi = lo + r.randint(0, MAX_LIST_LEN)
            iterables.append(f"range({lo}, {hi})")
            iterables.append(repr(r.choice(STR_LITERALS)))
        arg = r.choice(iterables) if iterables else "[]"
        if op in ("min", "max") and arg == "[]" and r.random() < 0.7:
            arg = f"[{self.int_expr(env, 1)}]"
        return [f"print({op}({arg}))"]

    def one_char_str(self, env: Env) -> str:
        """Render one single-character str expression for ``ord``.

        Tracked length-1 strings read directly when one exists (``for``
        targets over one-char iterables land here with length 1);
        otherwise a fresh one-character literal spells inline. Both are
        ASCII by construction, so ``ord`` is exact on both sides.

        Args:
            env: Names available for operands.

        Returns:
            Source text of a length-1 str (a tracked name or a literal).
        """
        ones = [name for name, length in env.strs.items() if length == 1]
        if ones and self.rng.random() < 0.5:
            return self.rng.choice(sorted(ones))
        return repr(self.rng.choice(ONE_CHAR_LITERALS))

    def isinstance_value(self, env: Env) -> str:
        """Render one value expression for an ``isinstance`` probe.

        Any tracked value qualifies (the helper never aborts: every
        tag tests its bits and misses read ``False``), plus the
        ``True``/``False``/``None`` singletons for the bool/int
        asymmetry and the none-matches rows. Fresh literals cover the
        empty-program case with no tracked names yet.

        Args:
            env: Names available for operands.

        Returns:
            Source text of the tested value.
        """
        pool: list[str] = (
            list(env.ints)
            + list(env.floats)
            + sorted(env.lists)
            + sorted(env.tuples)
            + sorted(env.strs)
            + sorted(env.dicts)
            + sorted(env.sets)
            + ["True", "False", "None"]
        )
        if pool and self.rng.random() < 0.8:
            return self.rng.choice(pool)
        return self.rng.choice(["1", "'a'", "[1]", "(1,)", "{1}", "2.5"])

    def isinstance_types(self) -> str:
        """Render one admitted ``isinstance`` second argument.

        A bare admitted name most of the time, a flat tuple of one to
        three distinct admitted names next (singleton tuples keep the
        trailing comma half the time), and the empty tuple — never
        matching, like CPython — rarely. ``dict`` never appears (it
        refuses at compile time: instances share its tag).

        Returns:
            Source text of the type name or tuple.
        """
        r = self.rng
        roll = r.random()
        if roll < 0.10:
            return "()"
        if roll < 0.45:
            return r.choice(ISINSTANCE_NAMES)
        chosen = r.sample(ISINSTANCE_NAMES, r.randint(1, 3))
        inner = ", ".join(chosen)
        if len(chosen) == 1 and r.random() < 0.5:
            inner += ","
        return f"({inner})"

    def repr_probe(self, env: Env) -> list[str]:
        """Render one ``repr`` probe: a scalar/container spelling, rarely cyclic.

        Most probes print ``repr`` of a tracked value or a nested
        literal container; a minority emit a cyclic trio (list or dict
        self-reference, or a tuple-indirect cycle) under fresh
        untracked names. Untracked names keep later statements from
        ever observing the cycle except through ``repr``, which
        terminates with CPython's markers on both sides.

        Args:
            env: Names available for operands.

        Returns:
            Source lines: one print, or the cyclic build plus print.
        """
        if self.rng.random() < 0.15:
            return self.repr_cycle()
        return [f"print(repr({self.repr_value(env, 2)}))"]

    def repr_cycle(self) -> list[str]:
        """Render one cyclic-container ``repr`` trio under fresh names.

        The names stay untracked (never added to ``env``), so no later
        statement can print or compare the cycle raw — only this
        probe's ``repr`` observes it, spelling markers on both sides.

        Returns:
            Build plus mutation plus ``print(repr(...))`` lines.
        """
        r = self.rng
        kind = r.choice(["list", "dict", "tuple"])
        if kind == "dict":
            name = self.fresh()
            return [f"{name} = {{}}", f"{name}['s'] = {name}", f"print(repr({name}))"]
        if kind == "tuple":
            elem = self.fresh()
            name = self.fresh()
            return [
                f"{elem} = []",
                f"{name} = ({elem},)",
                f"{elem}.append({name})",
                f"print(repr({name}))",
            ]
        name = self.fresh()
        return [f"{name} = []", f"{name}.append({name})", f"print(repr({name}))"]

    def repr_scalar(self, env: Env) -> str:
        """Render one scalar ``repr`` operand (tracked name or literal).

        Tracked ints/floats/strs/lists/tuples/dicts/sets all spell
        exactly (tracked sets exclude strings by construction, so table
        order is deterministic), plus the ``True``/``False``/``None``
        singletons and fresh int/float/str/bool/None literals covering
        the empty-program case.

        Args:
            env: Names available for operands.

        Returns:
            Source text of the operand.
        """
        r = self.rng
        pool: list[str] = (
            list(env.ints)
            + list(env.floats)
            + sorted(env.strs)
            + sorted(env.lists)
            + sorted(env.tuples)
            + sorted(env.dicts)
            + sorted(env.sets)
            + ["True", "False", "None"]
        )
        if pool and r.random() < 0.75:
            return r.choice(pool)
        return r.choice(
            [
                str(r.randint(-20, 20)),
                r.choice(FLOAT_LITERALS),
                repr(r.choice(STR_LITERALS)),
                "True",
                "False",
                "None",
            ]
        )

    def repr_key(self) -> str:
        """Render one int/str dict-key literal for a ``repr`` display.

        Bools and ``None`` stay out (int/bool/``None`` equivalence
        classes would collapse entries): plain ints and quoted strs
        spell deterministically on both sides.

        Returns:
            Source text of the key literal.
        """
        r = self.rng
        if r.random() < 0.5:
            return str(r.randint(0, 9))
        return repr(r.choice(STR_LITERALS))

    def repr_value(self, env: Env, depth: int) -> str:
        """Render one nested ``repr`` operand (scalars plus displays).

        Lists, tuples, and dicts nest scalars (dict keys stay int/str
        literals); sets hold small ints/bools only, so their table
        order matches CPython exactly. An empty set spells ``set()``.

        Args:
            env: Names available for operands.
            depth: Remaining nesting budget; 0 forces a scalar.

        Returns:
            Source text of the operand.
        """
        r = self.rng
        if depth <= 0 or r.random() < 0.55:
            return self.repr_scalar(env)
        kind = r.choice(["list", "tuple", "dict", "set"])
        n = r.randint(0, 3)
        if kind == "list":
            inner = ", ".join(self.repr_value(env, depth - 1) for _ in range(n))
            return f"[{inner}]"
        if kind == "tuple":
            elts = [self.repr_value(env, depth - 1) for _ in range(n)]
            if n == 1:
                return f"({elts[0]},)"
            return "(" + ", ".join(elts) + ")"
        if kind == "dict":
            pairs = [f"{self.repr_key()}: {self.repr_value(env, depth - 1)}" for _ in range(n)]
            return "{" + ", ".join(pairs) + "}"
        members = [r.choice([str(r.randint(0, 9)), "True", "False"]) for _ in range(n)]
        if not members:
            return "set()"
        return "{" + ", ".join(members) + "}"

    def _comp_filter(self, target: str, elem_kind: str) -> str:
        """Render one optional ``if`` filter fragment for a target.

        Args:
            target: Name to compare (the first name of a tuple target).
            elem_kind: ``"str"`` for a string comparison, else an int one.

        Returns:
            ``" if <test>"`` most of the time, else ``""``.
        """
        r = self.rng
        if r.random() >= 0.6:
            return ""
        if elem_kind == "str":
            return f" if {target} {r.choice(['==', '!=', '<', '>', '<=', '>='])} {repr(r.choice(STR_LITERALS))}"
        return f" if {target} {r.choice(['<', '>', '==', '!=', '<=', '>='])} {r.randint(0, 5)}"

    def _nested_comp_expr(self, env: Env, scope: list[str] | None) -> str:
        """Render one inner list comprehension as an outer element.

        The inner loop is a single ``for`` over a fresh anonymous int
        list with an optional filter; its element may read the outer
        comprehension targets already tracked in ``env`` (ints only),
        giving depth-2 coverage with outer references. The inner
        iterable is built before the inner target is registered, so it
        can never read itself.

        Args:
            env: Tracked names with the outer targets visible as ints.
            scope: Enclosing function slots, or None at top level.

        Returns:
            Source text of the inner comprehension.
        """
        r = self.rng
        n = r.randint(0, MAX_LIST_LEN)
        elts = ", ".join(self.int_expr(env, 1) for _ in range(n))
        inner = self.fresh("q")
        env.ints.append(inner)
        if scope is not None:
            scope.append(inner)
        filt = self._comp_filter(inner, "int")
        base = r.choice([inner] + [name for name in env.ints if name != inner])
        elt = r.choice([base, f"{base} * 2", f"{base} + 1"])
        return f"[{elt} for {inner} in [{elts}]{filt}]"

    def compop(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render one list/dict/set comprehension with fors plus ifs.

        Shapes cover the generalized subset: single-``for`` list/dict
        comprehensions, single- and multi-``for`` set comprehensions,
        multi-``for`` nests (two, rarely three levels), and nested
        comprehensions (an inner list comprehension as the outer
        element). Extra levels stay on the int path: later iterables
        are built before their own target is registered (so they may
        read earlier targets but never themselves) as fresh int lists,
        ``range`` windows over an int expression, or literal pair lists
        with flat tuple targets. Set elements are ints only (sometimes
        modulo-folded for dummy/table-growth coverage), so printing a
        result stays deterministic on both sides — str members are never
        generated, matching the corpus rule (tracked lists and dicts
        are excluded as set sources: a tracked list may hold strs from
        an earlier str-path comprehension, and dict keys may be strs).
        The target is forgotten
        afterwards (aython leaks it like a ``for`` target while CPython
        keeps comprehensions scoped, so reading it later would diverge).

        Args:
            env: Tracked names; the result is recorded, every target is
                dropped again.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One source line assigning the comprehension result.
        """
        r = self.rng
        iterable, elem_kind = self.sound_iterable(env)
        snap = self.snapshot(env)
        targets: list[str] = []
        first = self.fresh("q")
        targets.append(first)
        if elem_kind == "str":
            env.strs[first] = 1
        else:
            env.ints.append(first)
        if scope is not None:
            scope.append(first)
        clauses: list[tuple[str, str]] = [(first, iterable)]
        filters: list[str] = [self._comp_filter(first, elem_kind)]
        # Extra levels stay int-only: a str outer target keeps the
        # single-for shape below.
        if elem_kind != "str" and r.random() < 0.35:
            extra = 2 if r.random() < 0.15 else 1
            for _ in range(extra):
                shape = r.choice(["list", "range", "pairs"])
                if shape == "pairs":
                    pairs = ", ".join(
                        f"({self.int_expr(env, 1)}, {self.int_expr(env, 1)})"
                        for _ in range(r.randint(1, 3))
                    )
                    inner_iter = f"[{pairs}]"
                    first2 = self.fresh("q")
                    second2 = self.fresh("q")
                    targets += [first2, second2]
                    env.ints += [first2, second2]
                    if scope is not None:
                        scope += [first2, second2]
                    clauses.append((f"{first2}, {second2}", inner_iter))
                    filters.append(self._comp_filter(first2, "int"))
                else:
                    if shape == "list":
                        elts = ", ".join(self.int_expr(env, 1) for _ in range(r.randint(0, 3)))
                        inner_iter = f"[{elts}]"
                    else:
                        base = self.int_expr(env, 1)
                        inner_iter = f"range({base}, ({base}) + {r.randint(1, 3)})"
                    target = self.fresh("q")
                    targets.append(target)
                    env.ints.append(target)
                    if scope is not None:
                        scope.append(target)
                    clauses.append((target, inner_iter))
                    filters.append(self._comp_filter(target, "int"))
        suffix = "".join(f" for {target} in {inner_iter}{filt}" for (target, inner_iter), filt in zip(clauses, filters))
        # Set results print table-ordered, so their members must be
        # int-certain: a tracked list may hold strs from an earlier
        # str-path comprehension (recorded only as length 0), and dict
        # keys may be strs, so either source falls back to list/dict
        # (whose prints are insertion-ordered and deterministic).
        set_safe = iterable not in env.lists and iterable not in env.dicts
        if elem_kind == "str" or r.random() < 0.4:
            if elem_kind == "str":
                elt = first if r.random() < 0.7 else f"{first} + {repr(r.choice(STR_LITERALS))}"
                line = f"[{elt}{suffix}]"
            elif len(clauses) == 1 and r.random() < 0.25:
                line = f"[{self._nested_comp_expr(env, scope)}{suffix}]"
            else:
                base = r.choice(targets)
                elt = r.choice([base, f"{base} * 2", f"{base} + 1", f"({base} * {r.randint(0, 3)})", f"({base} % 3)"])
                line = f"[{elt}{suffix}]"
            name = self.fresh("c")
            if scope is not None:
                scope.append(name)
            self.restore(env, snap)
            # Result length is data-dependent; track conservatively as
            # empty so later indexed ops stay guarded (appends still
            # grow both sides safely, and ``len`` prints the true value).
            env.lists[name] = 0
            if scope is not None and name not in scope:
                scope.append(name)
            return [f"{name} = {line}"]
        if not set_safe or r.random() < 0.6:
            if elem_kind == "str":
                key = first
                val: str = self.int_expr(env, 1)
            else:
                base = r.choice(targets)
                key = r.choice([base, f"{base} * 2"])
                val = self.int_expr(env, 1)
            line = f"{{{key}: {val}{suffix}}}"
            name = self.fresh("e")
            if scope is not None:
                scope.append(name)
            self.restore(env, snap)
            env.dicts[name] = (0, set())
            if scope is not None and name not in scope:
                scope.append(name)
            return [f"{name} = {line}"]
        base = r.choice(targets)
        elt = r.choice([base, f"{base} * 2", f"{base} + 1", f"({base} % 3)", f"({base} * {r.randint(0, 3)})"])
        line = f"{{{elt}{suffix}}}"
        name = self.fresh("s")
        if scope is not None:
            scope.append(name)
        self.restore(env, snap)
        # Members are ints by construction (never strs), so printing
        # the result stays deterministic; track empty so later
        # remove/pop stay guarded while add/discard/in/len stay sound.
        env.sets[name] = set()
        if scope is not None and name not in scope:
            scope.append(name)
        return [f"{name} = {line}"]

    def iostmt(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render one ``read_file`` or ``argv`` probe with sound args.

        ``read_file`` targets a harness-written data file (length is
        known, so the result joins the str pool) or rarely a missing
        path (both sides abort ``FileNotFoundError``). ``argv`` reads
        never touch ``[0]`` (ELF vs source path diverges) and the list
        itself is forgotten afterwards so later int-list ops cannot
        mistake its str elements for ints.

        Args:
            env: Tracked names; updated for fresh ``read_file`` results.
            scope: Enclosing function slots, or None at top level.

        Returns:
            One to three source lines.
        """
        r = self.rng
        if r.random() < 0.5 and self.read_paths:
            if r.random() < 0.85:
                path = r.choice(self.read_paths)
            else:
                path = MISSING_PATH
            if path == MISSING_PATH:
                return [f"print(len(read_file({path!r})))" if r.random() < 0.5 else f"print(read_file({path!r}))"]
            try:
                length = len(open(path, encoding="utf-8").read())
            except OSError:
                length = 0
            name = self.fresh("f")
            env.strs[name] = length
            if scope is not None:
                scope.append(name)
            if r.random() < 0.5:
                return [f"{name} = read_file({path!r})"]
            return [f"{name} = read_file({path!r})", f"print(len({name}))"]
        name = self.fresh("g")
        if scope is not None:
            scope.append(name)
        argc = 1 + len(self.current_argv)
        lines = [f"{name} = argv()", f"print(len({name}))", f"print({name}[1:])"]
        if self.current_argv:
            idx = r.randint(1, len(self.current_argv))
            lines.append(f"print({name}[{idx}])")
        return lines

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
        last, so the counter always reaches the bound. Any body write
        to the counter (plain or augmented) is dropped.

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
                if line.startswith(f"{ctr} "):
                    continue
                lines.append(f"    {line}")
        self.restore(env, snap)
        lines.append(f"    {ctr} = {ctr} + 1")
        return lines

    def for_stmt(self, env: Env, scope: list[str] | None) -> list[str]:
        """Render a ``for`` loop over a bounded iterable.

        The iterable is usually built inline (never a tracked name), so
        body statements cannot mutate or rebind what is being iterated:
        every loop terminates after a bounded number of passes. Tracked
        pools appear only with known element types. ``enumerate``,
        ``zip``, and ``reversed`` appear here (never printed directly,
        where they diverge). Bodies allow ``if`` and ``while`` (fresh
        counters); nested ``for`` never appears because ``stmt`` does
        not offer it.

        Args:
            env: Tracked names; fresh targets are dropped afterwards
                (CPython leaks them, but forgetting is always sound).
            scope: Enclosing function slots, or None at top level.

        Returns:
            Source lines for the loop.
        """
        r = self.rng
        kind = r.choice(["list", "str", "range", "dict", "tuple", "enumerate", "zip", "reversed", "set"])
        if kind == "list":
            elts = ", ".join(self.int_expr(env, 1) for _ in range(r.randint(0, 4)))
            iterable = f"[{elts}]"
            elem = "int"
        elif kind == "str":
            iterable = repr(r.choice(STR_LITERALS))
            elem = "str"
        elif kind == "dict":
            pairs = ", ".join(f"{k}: {self.int_expr(env, 1)}" for k in r.sample(range(20), r.randint(1, 3)))
            iterable = "{" + pairs + "}"
            elem = "int"
        elif kind == "tuple":
            elts = ", ".join(self.int_expr(env, 1) for _ in range(r.randint(0, 4)))
            if "," in elts and r.random() < 0.5:
                iterable = f"({elts})"
            elif elts:
                iterable = f"({elts},)" if "," not in elts else f"({elts})"
            else:
                iterable = "()"
            elem = "int"
        elif kind == "enumerate":
            elts = ", ".join(self.int_expr(env, 1) for _ in range(r.randint(0, 4)))
            base = f"[{elts}]"
            if r.random() < 0.3:
                start = r.choice([str(r.randint(0, 5))] + (env.ints or []))
                iterable = f"enumerate({base}, {start})"
            else:
                iterable = f"enumerate({base})"
            elem = "pair"
        elif kind == "zip":
            elts_a = ", ".join(self.int_expr(env, 1) for _ in range(r.randint(0, 4)))
            elts_b = ", ".join(self.int_expr(env, 1) for _ in range(r.randint(0, 4)))
            iterable = f"zip([{elts_a}], [{elts_b}])"
            elem = "pair"
        elif kind == "reversed":
            inner_kind = r.choice(["list", "str", "tuple", "range"])
            if inner_kind == "list":
                elts = ", ".join(self.int_expr(env, 1) for _ in range(r.randint(0, 4)))
                iterable = f"reversed([{elts}])"
                elem = "int"
            elif inner_kind == "str":
                iterable = f"reversed({repr(r.choice(STR_LITERALS))})"
                elem = "str"
            elif inner_kind == "tuple":
                elts = ", ".join(self.int_expr(env, 1) for _ in range(r.randint(0, 4)))
                iterable = f"reversed(({elts}))" if elts else "reversed(())"
                elem = "int"
            else:
                lo = r.randint(0, 5)
                hi = lo + r.randint(0, 5)
                iterable = f"reversed(range({lo}, {hi}))"
                elem = "int"
        elif kind == "set":
            elts = ", ".join(self.int_expr(env, 1) for _ in range(r.randint(0, 4)))
            iterable = "{" + elts + "}" if elts else "{0} - {0}"
            elem = "int"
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
            elem = "int"
        snap = self.snapshot(env)
        if elem == "pair":
            first = self.fresh("x")
            second = self.fresh("y")
            lines = [f"for {first}, {second} in {iterable}:"]
            env.ints.append(first)
            env.ints.append(second)
            if scope is not None:
                scope.append(first)
                scope.append(second)
        else:
            target = self.fresh("x")
            lines = [f"for {target} in {iterable}:"]
            # Track the target by element type so later reads stay sound:
            # ints stay ints, one-char strings go in the str pool (len 1).
            # Everything else would abort the same way on both sides.
            if elem == "str":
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
        ``try`` still gets corpus coverage). Some handlers spell as
        tuples (pairs, trailing commas, singletons, rarely the empty
        tuple that never matches); every listed kind stays supported,
        so both sides agree whether the handler fires. About half the
        time an ``else`` arm is appended: it runs only when the body
        completes cleanly, so its statements are plain (never
        ``raise``) and anything they bind is forgotten afterwards,
        exactly like handler bodies. Names bound inside are forgotten
        afterwards, exactly like ``if`` branches.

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
                lines.append(f"    {self.try_raise(env)}")
            else:
                for line in self.stmt(env, sub, False, scope):
                    lines.append(f"    {line}")
        self.restore(env, snap)
        kinds = [k for k in TRY_KINDS if r.random() < 0.4]
        if not kinds or r.random() < 0.25:
            kinds.append(r.choice(["", "Exception"]))
        for kind in kinds[:2]:
            lines.append(self._handler_line(kind))
            for _ in range(r.randint(1, 2)):
                for line in self.stmt(env, 0, False, scope):
                    lines.append(f"    {line}")
            self.restore(env, snap)
        if r.random() < 0.5:
            lines.append("else:")
            for _ in range(r.randint(1, 2)):
                for line in self.stmt(env, 0, False, scope):
                    lines.append(f"    {line}")
            self.restore(env, snap)
        return lines

    def try_raise(self, env: Env) -> str:
        """Render one ``raise`` line for a ``try`` body.

        Usually a supported kind; sometimes a bound plain value
        (``raise x`` over an int/str/list name). The value form
        evaluates first and aborts ``TypeError`` on both sides —
        caught by a ``TypeError``/bare/``Exception`` handler or
        propagated identically, since handler dispatch keys on the
        same kind id. Instance names from :meth:`classop` are tracked
        nowhere, so an exception-subclass instance can never be
        picked here.

        Args:
            env: Tracked names shared by the body and handlers.

        Returns:
            One unindented ``raise ...`` source line.
        """
        r = self.rng
        if r.random() < RAISE_EXPR_CHANCE:
            candidates = list(env.ints) + list(env.strs) + list(env.lists)
            if candidates:
                return f"raise {r.choice(candidates)}"
        return f"raise {r.choice(TRY_KINDS)}"

    def _handler_line(self, kind: str) -> str:
        """Render one ``except`` header, sometimes as a kind tuple.

        A concrete kind may pair with a second sampled kind (trailing
        comma optional), shrink to a ``(kind,)`` singleton, or — rarely —
        widen to an empty ``()`` that never matches (both sides then
        agree on the miss). Catch-alls stay bare. Duplicates are kept:
        CPython allows them and the first match wins identically.

        Args:
            kind: Sampled handler kind (empty means bare ``except:``).

        Returns:
            The ``except ...:`` header line.
        """
        r = self.rng
        if not kind or r.random() >= 0.35:
            return f"except {kind}:" if kind else "except:"
        roll = r.random()
        if roll < 0.1:
            return "except ():"
        if roll < 0.25:
            return f"except ({kind},):"
        other = r.choice(TRY_KINDS)
        comma = "," if r.random() < 0.5 else ""
        return f"except ({kind}, {other}{comma}):"

    def flex_sig(self, tag: int) -> FlexSig:
        """Draw one random flexible signature with int defaults.

        Positional counts stay 0-2; trailing positionals may default to
        small ints. ``*args``, keyword-only params (required or int
        defaulted), and ``**kwargs`` each appear with independent
        probability, keeping every shape common enough to cover.

        Args:
            tag: Unique numeric tag scoping the ``*``/``**`` names.

        Returns:
            The drawn signature.
        """
        r = self.rng
        npos = r.randint(0, MAX_PARAMS)
        pos = [f"p{i}" for i in range(npos)]
        defaults: dict[str, int] = {}
        if npos and r.random() < 0.5:
            for name in pos[r.randint(0, npos - 1):]:
                defaults[name] = r.randint(INT_LO, INT_HI)
        vararg = r.random() < 0.3
        kwonly: list[str] = []
        kwdefaults: dict[str, int] = {}
        if r.random() < 0.35:
            for i in range(r.randint(1, MAX_KWONLY)):
                name = f"w{i}"
                kwonly.append(name)
                if r.random() < 0.5:
                    kwdefaults[name] = r.randint(INT_LO, INT_HI)
        kwarg = r.random() < 0.3
        return FlexSig(pos=pos, defaults=defaults, vararg=vararg, kwonly=kwonly, kwdefaults=kwdefaults, kwarg=kwarg, tag=tag)

    def flex_call(self, env: Env, fname: str, sig: FlexSig) -> str:
        """Render one valid call to a flexible signature.

        Expanded positionals cover ``pos[0:m]`` (``m`` past every
        required positional, plus extras only when ``*args`` exists);
        one slice may spell as ``*[...]``. Keywords cover the rest plus
        required keyword-only params (extras only when ``**kwargs``
        exists); a subset may spell as ``**{...}``. Every value is a
        small int expression, so both sides bind identically.

        Args:
            env: Top-level tracked names for argument values.
            fname: Function name to call.
            sig: The callee's flexible signature.

        Returns:
            Source text of the call.
        """
        r = self.rng
        npos = len(sig.pos)
        nrequired = npos - len(sig.defaults)
        extra = r.randint(0, 2) if sig.vararg else 0
        m = r.randint(nrequired, npos + extra)
        values = [self.int_expr(env, 2) for _ in range(m)]
        # Positional chunk: optionally spell one slice as *[...].
        chunks: list[str] = []
        if m >= 2 and r.random() < 0.35:
            cut = r.randint(0, m - 1)
            width = r.randint(1, m - cut)
            if cut:
                chunks.append(", ".join(values[:cut]))
            chunks.append(f"*[{', '.join(values[cut:cut + width])}]")
            if cut + width < m:
                chunks.append(", ".join(values[cut + width:]))
        elif values:
            chunks.append(", ".join(values))
        # Keywords: uncovered defaulted positionals, required kwonly,
        # optional defaulted kwonly, extras when **kwargs exists.
        kwpairs: list[tuple[str, str]] = []
        for name in sig.pos[m:npos]:
            if name in sig.defaults and r.random() < 0.5:
                continue
            kwpairs.append((name, self.int_expr(env, 2)))
        for name in sig.kwonly:
            if name in sig.kwdefaults and r.random() < 0.5:
                continue
            kwpairs.append((name, self.int_expr(env, 2)))
        if sig.kwarg and r.random() < 0.5:
            for i in range(r.randint(1, 2)):
                kwpairs.append((f"z{i}", self.int_expr(env, 2)))
        # Optionally spell a trailing subset as **{...}.
        plain = list(kwpairs)
        packed: list[tuple[str, str]] = []
        if plain and r.random() < 0.35:
            cut = r.randint(0, len(plain) - 1)
            packed = plain[cut:]
            plain = plain[:cut]
        parts = list(chunks)
        parts += [f"{name}={value}" for name, value in plain]
        if packed:
            inner = ", ".join(f"{name!r}: {value}" for name, value in packed)
            parts.append(f"**{{{inner}}}")
        return f"{fname}({', '.join(parts)})"

    def funcdef(self, env: Env, fname: str, sig: "FlexSig") -> list[str]:
        """Render one non-recursive function definition.

        Bodies use straight-line code plus ``if``; calls may only target
        earlier functions (DAG, so every call terminates). Positional
        and keyword-only params are modeled as ints; ``*args``/``**kwargs``
        names exist as slots but are never read (they hold a tuple/dict).

        Args:
            env: Top-level tracked names for call arguments.
            fname: Fresh function name.
            sig: Flexible signature to emit.

        Returns:
            Source lines for the whole definition.
        """
        r = self.rng
        parts: list[str] = []
        for name in sig.pos:
            if name in sig.defaults:
                parts.append(f"{name}={sig.defaults[name]}")
            else:
                parts.append(name)
        if sig.vararg:
            parts.append(f"*v{sig.tag}")
        elif sig.kwonly:
            parts.append("*")
        for name in sig.kwonly:
            if name in sig.kwdefaults:
                parts.append(f"{name}={sig.kwdefaults[name]}")
            else:
                parts.append(name)
        if sig.kwarg:
            parts.append(f"**k{sig.tag}")
        slots: list[str] = list(sig.pos)
        if sig.vararg:
            slots.append(f"v{sig.tag}")
        slots.extend(sig.kwonly)
        if sig.kwarg:
            slots.append(f"k{sig.tag}")
        local = Env(ints=list(sig.pos) + list(sig.kwonly), floats=[], lists={}, tuples={}, strs={}, dicts={}, funcs=dict(env.funcs))
        lines = [f"def {fname}({', '.join(parts)}):"]
        body: list[str] = []
        for _ in range(r.randint(1, 4)):
            for line in self.stmt(local, 1, False, slots):
                body.append(f"    {line}")
        if r.random() < 0.7:
            body.append(f"    return {self.printable(local)}")
        else:
            body.append("    return")
        return lines + body

    def class_const_text(self) -> str:
        """Render one class-value constant (int/float/str/bool/None/tuple).

        Only immutable literals and tuples thereof, so construction
        copy-down is unobservable sharing-safe on both sides. Ints stay
        small (no overflow), floats come from the finite pool, strs from
        the ASCII pool, and tuples nest at most once with 0-3 elements
        (empty tuples included).

        Returns:
            Source text of the constant.
        """
        r = self.rng
        roll = r.random()
        if roll < 0.15:
            return str(r.randint(0, 9))
        if roll < 0.25:
            return r.choice(FLOAT_LITERALS)
        if roll < 0.35:
            return repr(r.choice(STR_LITERALS))
        if roll < 0.45:
            return r.choice(["True", "False", "None"])
        depth = 1 if r.random() < 0.3 else 0
        n = r.randint(0, 3)
        if n == 0:
            return "()"
        elts: list[str] = []
        for _ in range(n):
            sub = r.random()
            if depth > 0 and sub < 0.2:
                inner_n = r.randint(0, 2)
                if inner_n == 0:
                    elts.append("()")
                else:
                    inner = ", ".join(str(r.randint(0, 9)) for _ in range(inner_n))
                    elts.append(f"({inner},)" if inner_n == 1 else f"({inner})")
            elif sub < 0.35:
                elts.append(str(r.randint(0, 9)))
            elif sub < 0.5:
                elts.append(r.choice(FLOAT_LITERALS))
            elif sub < 0.65:
                elts.append(repr(r.choice(STR_LITERALS)))
            else:
                elts.append(r.choice(["True", "False", "None"]))
        if n == 1:
            return f"({elts[0]},)"
        return f"({', '.join(elts)})"

    def classop(self, env: Env) -> list[str]:
        """Render one base/subclass pair plus construction and calls.

        Three in ten programs instead render a two-base triple via
        :meth:`multiclassop` (disjoint bases, C3 value/``__init__``
        resolution). Otherwise the base defines ``__init__`` (an int
        field with a small int default) plus two int methods and one or
        two class-value constants (``K1``, ``K2``:
        int/float/str/bool/None/tuple only, so copy-down is
        sharing-safe); the subclass adds two fresh methods (never an
        override, so program-wide short-name resolution stays sound)
        that call the inherited ones, overrides one value (subclass
        wins by copy-down, unlike method overrides which stay refused)
        and adds a fresh one, with either an inherited ``__init__``
        (construction with zero or one argument, exercising the chain)
        or its own two-field ``__init__``. One base in four instead
        subclasses an erased builtin exception (``ValueError`` and
        friends, which vanish at compile time like ``object``),
        exercising the exception-base slice with the same methods and
        construction. Every printed value is an int or an immutable
        constant (method results, attribute loads, and class values):
        instances themselves never print (that spells the namespace
        here and an object address in CPython). The instance binds a
        fresh name tracked nowhere, so later statements cannot mistake
        it for a pool value.

        Args:
            env: Top-level tracked names; untouched (the instance and
                its fields live outside every pool).

        Returns:
            Source lines for the two class statements, one
            construction, and several inherited-call prints.
        """
        r = self.rng
        if r.random() < 0.30:
            return self.multiclassop(env)
        base = self.fresh("B")
        sub = self.fresh("D")
        get = self.fresh("g")
        add = self.fresh("h")
        new = self.fresh("k")
        extra = self.fresh("w")
        field_default = r.randint(0, 9)
        add_default = r.randint(0, 9)
        extra_default = r.randint(0, 9)
        exc_base = ""
        if r.random() < 0.25:
            exc_base = f"({r.choice(sorted(frontend.EXC_ERASED_BASES))})"
        base_k1 = self.class_const_text()
        base_k2 = self.class_const_text()
        sub_k1 = self.class_const_text()
        sub_k3 = self.class_const_text()
        lines = [
            f"class {base}{exc_base}:",
            f"    K1 = {base_k1}",
            f"    K2 = {base_k2}",
            f"    def __init__(self, a={field_default}):",
            "        self.n = a",
            f"    def {get}(self):",
            "        return self.n",
            f"    def {add}(self, k={add_default}):",
            "        self.n = self.n + k",
            "        return self.n",
        ]
        own_init = r.random() < 0.5
        if own_init:
            other_default = r.randint(0, 9)
            lines += [
                f"class {sub}({base}):",
                f"    K1 = {sub_k1}",
                f"    K3 = {sub_k3}",
                f"    def __init__(self, a={field_default}, b={other_default}):",
                "        self.n = a",
                "        self.m = b",
                f"    def {new}(self):",
                "        return self.n + self.m",
                f"    def {extra}(self, k={extra_default}):",
                f"        return self.{add}(k) + self.{get}()",
            ]
        else:
            lines += [
                f"class {sub}({base}):",
                f"    K1 = {sub_k1}",
                f"    K3 = {sub_k3}",
                f"    def {new}(self):",
                f"        return self.{get}() + 1",
                f"    def {extra}(self, k={extra_default}):",
                f"        return self.{add}(k) + self.{get}()",
            ]
        inst = self.fresh("i")
        if r.random() < 0.5:
            lines.append(f"{inst} = {sub}()")
        else:
            lines.append(f"{inst} = {sub}({r.randint(0, 9)})")
        lines.append(f"print({inst}.{get}())")
        lines.append(f"print({inst}.{new}())")
        if r.random() < 0.5:
            lines.append(f"print({inst}.{extra}())")
        else:
            lines.append(f"print({inst}.{extra}({r.randint(0, 9)}))")
        if own_init:
            lines.append(f"print({inst}.m)")
        else:
            lines.append(f"print({inst}.n)")
        lines.append(f"print({inst}.K1)")
        lines.append(f"print({inst}.K3)")
        return lines

    def multiclassop(self, env: Env) -> list[str]:
        """Render two disjoint bases plus a two-base subclass and calls.

        Both bases define disjoint int methods over one int field plus
        disjoint class-value constants; the subclass inherits all four
        methods (never an override, so program-wide short-name
        resolution stays sound), overrides one value (subclass wins by
        copy-down) and adds a fresh one, and leaves one conflicting
        value name (``KC``) alone so the print pins left-first C3
        resolution. Each base defines ``__init__`` (an int field with
        a small int default) most of the time: the subclass then
        inherits the first base's (nearest in MRO order), while a base
        without one exercises the walk past it — and when neither base
        defines one the instance is constructed with zero arguments
        (anything passed would refuse at compile time on both sides).
        Every printed value is an int or an immutable constant, as in
        :meth:`classop`.

        Args:
            env: Top-level tracked names; untouched (the instance and
                its fields live outside every pool).

        Returns:
            Source lines for the three class statements, one
            construction, and several inherited-call prints.
        """
        r = self.rng
        left = self.fresh("B")
        right = self.fresh("C")
        sub = self.fresh("D")
        get_l = self.fresh("g")
        add_l = self.fresh("h")
        get_r = self.fresh("i")
        add_r = self.fresh("j")
        new = self.fresh("k")
        extra = self.fresh("w")
        left_init = r.random() < 0.7
        right_init = r.random() < 0.7
        default_l = r.randint(0, 9)
        default_r = r.randint(0, 9)
        add_default_l = r.randint(0, 9)
        add_default_r = r.randint(0, 9)
        extra_default = r.randint(0, 9)
        k1 = self.class_const_text()
        kc_l = self.class_const_text()
        k2 = self.class_const_text()
        kc_r = self.class_const_text()
        sub_k1 = self.class_const_text()
        sub_k3 = self.class_const_text()
        lines = [f"class {left}:"]
        if left_init:
            lines += [
                f"    K1 = {k1}",
                f"    KC = {kc_l}",
                f"    def __init__(self, a={default_l}):",
                "        self.n = a",
            ]
        else:
            lines += [
                f"    K1 = {k1}",
                f"    KC = {kc_l}",
            ]
        lines += [
            f"    def {get_l}(self):",
            "        return self.n",
            f"    def {add_l}(self, k={add_default_l}):",
            "        self.n = self.n + k",
            "        return self.n",
        ]
        lines += [f"class {right}:"]
        if right_init:
            lines += [
                f"    K2 = {k2}",
                f"    KC = {kc_r}",
                f"    def __init__(self, a={default_r}):",
                "        self.n = a",
            ]
        else:
            lines += [
                f"    K2 = {k2}",
                f"    KC = {kc_r}",
            ]
        lines += [
            f"    def {get_r}(self):",
            "        return self.n + 1",
            f"    def {add_r}(self, k={add_default_r}):",
            "        self.n = self.n + k",
            "        return self.n",
        ]
        lines += [
            f"class {sub}({left}, {right}):",
            f"    K1 = {sub_k1}",
            f"    K3 = {sub_k3}",
            f"    def {new}(self):",
            f"        return self.{get_l}() + self.{get_r}()",
            f"    def {extra}(self, k={extra_default}):",
            f"        return self.{add_l}(k) + self.{add_r}(k)",
        ]
        inst = self.fresh("i")
        if left_init or right_init:
            if r.random() < 0.5:
                lines.append(f"{inst} = {sub}()")
            else:
                lines.append(f"{inst} = {sub}({r.randint(0, 9)})")
            lines.append(f"print({inst}.{get_l}())")
            lines.append(f"print({inst}.{new}())")
            if r.random() < 0.5:
                lines.append(f"print({inst}.{extra}())")
            else:
                lines.append(f"print({inst}.{extra}({r.randint(0, 9)}))")
            lines.append(f"print({inst}.n)")
        else:
            # No ``__init__`` anywhere: the bare dict has no ``n`` and
            # any attribute read would abort KeyError here but raise
            # AttributeError under CPython, so only class values print.
            lines.append(f"{inst} = {sub}()")
        lines.append(f"print({inst}.K1)")
        lines.append(f"print({inst}.KC)")
        lines.append(f"print({inst}.K3)")
        return lines

    def program(self) -> str:
        """Render one complete terminating program.

        Functions come first (top-level ``def``), then an optional
        base/subclass pair, then main-line code
        with calls only to already-defined functions. An ``# mvp-argv:``
        header is emitted when this program reads ``argv`` (extras are
        chosen first so indexed loads stay in range), and a bare
        ``exit()``/``exit(0)`` — or, rarely, an uncaught ``raise`` of a
        bound int (both sides abort ``TypeError``) — may close the
        program as the final top-level statement.

        Returns:
            Full source text ending in a newline.
        """
        r = self.rng
        if r.random() < 0.3:
            self.current_argv = r.sample(ARGV_WORDS, r.randint(0, 2))
        else:
            self.current_argv = []
        env = Env()
        chunks: list[str] = []
        for fi in range(r.randint(0, MAX_FUNCS)):
            fname = f"f{fi}"
            env.funcs[fname] = self.flex_sig(fi)
        for fname, sig in env.funcs.items():
            chunks.extend(self.funcdef(env, fname, sig))
        if r.random() < 0.4:
            chunks.extend(self.classop(env))
        for _ in range(r.randint(3, MAX_STMTS)):
            chunks.extend(self.top_stmt(env))
        body = "\n".join(chunks)
        lines: list[str] = []
        if self.current_argv:
            lines.append(f"# mvp-argv: {' '.join(self.current_argv)}")
        if body:
            lines.append(body)
        if env.ints and r.random() < RAISE_UNCAUGHT_CHANCE:
            lines.append(f"raise {r.choice(env.ints)}")
        elif r.random() < 0.15:
            lines.append(r.choice(["exit()", "exit(0)"]))
        return "\n".join(lines) + "\n"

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
            sig = env.funcs[fname]
            # Bodies model every int param as an int (arithmetic,
            # ordering), so arguments must be int-valued; a string
            # argument reaching `p0 < p0` would be the documented
            # string-ordering divergence, not a bug. Return values stay
            # unrestricted: they only ever flow into print or a bare call.
            call = self.flex_call(env, fname, sig)
            if r.random() < 0.5:
                return [f"print({call})"]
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
    ``# mvp-argv:`` headers are honored on both sides.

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
    from .judge import parse_argv, run_cpython, run_elf

    extra = parse_argv(source)
    elf_out, elf_err, elf_rc, elf_timed_out = run_elf(elf_path, extra)
    py_out, py_err, py_rc, py_timed_out = run_cpython(source, extra)
    return compare_runs(elf_out, elf_rc, elf_err, py_out, py_rc, py_err, elf_timed_out, py_timed_out)


def write_data_files(out_dir: Path) -> list[str]:
    """Write fixed ASCII data files for ``read_file`` probes.

    Args:
        out_dir: Directory already created for this fuzz run.

    Returns:
        Absolute path strings for the written files, in order.
    """
    paths: list[str] = []
    for idx in range(DATA_FILE_COUNT):
        path = out_dir / f"{DATA_FILE_PREFIX}{idx}.txt"
        path.write_text(DATA_FILE_CONTENTS[idx % len(DATA_FILE_CONTENTS)], encoding="utf-8")
        paths.append(str(path.resolve()))
    return paths


def fuzz(count: int, seed: int, out_dir: Path, runtime_src: Path) -> int:
    """Generate, check, and report on ``count`` seeded programs.

    Every program is kept on disk (they are tiny) so any failure
    reproduces from the printed seed and file name. Data files for
    ``read_file`` are written once per run; each program picks its own
    ``# mvp-argv:`` extras deterministically from its seed.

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
    read_paths = write_data_files(out_dir)
    buckets: dict[str, int] = {}
    for i in range(count):
        rng = random.Random(seed + i)
        fuzzer = Fuzzer(rng, read_paths)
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
