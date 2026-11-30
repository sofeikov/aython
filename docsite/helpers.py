"""The functions a page can call in its source: `[[ runtime("int_add") ]]` and the rest.

Each page gets its own set (`page_helpers`), bound to the build's `Repo` and to
the page's position in the site, so links inside quiz and stepper text resolve
from that page. A helper that cannot find what it is asked for raises
`SourceError` and the build stops, naming the page.

Helpers that return a listing return one HTML block starting with `<pre`; put
the call on a line of its own, not indented and not inside a list item.
"""
from __future__ import annotations

import json
from collections.abc import Callable
from html import escape

from markdown_it import MarkdownIt

from .markdown import render_inline
from .sources import (ASM_LEXER, DEFAULT_CONTEXT, PYTHON_LEXER, Excerpt, Repo, SourceError, cut_around, cut_label,
                      highlight, listing)

# Heading a quiz shows unless the page gives another.
QUIZ_TITLE = "Check yourself"
# The fewest answers a quiz question may offer.
MIN_CHOICES = 2
# Keys a quiz question may have, and the ones it must have.
QUIZ_KEYS = {"q", "choices", "answer", "explain"}
QUIZ_REQUIRED = {"q", "choices", "answer"}
# Keys a stepper step may have.
STEP_KEYS = {"label", "note", "lines", "state"}


def _json_script(value: object) -> str:
    """Serialise a widget's configuration for a `<script type="application/json">` element.

    Args:
        value: Anything `json.dumps` accepts.

    Returns:
        JSON on one line, with "</" escaped so the text cannot close the script element.
    """
    return json.dumps(value, ensure_ascii=False).replace("</", "<\\/")


def _one_line(html: str) -> str:
    """Join rendered HTML onto one line, so the block it goes in is one Markdown HTML block.

    Args:
        html: Rendered inline Markdown.

    Returns:
        The same HTML with newlines turned into spaces.
    """
    return html.replace("\n", " ").strip()


class PageHelpers:
    """The helpers for one page."""

    def __init__(self, repo: Repo, md: MarkdownIt, root: str, repo_url: str, page: str) -> None:
        """Bind the helpers to a build and a page.

        Args:
            repo: The build's view of the repository.
            md: The Markdown parser, for the text inside quizzes and steppers.
            root: Relative path from the page to the site root.
            repo_url: The repository's GitHub URL, without a trailing slash.
            page: The page's source file, for error messages.
        """
        self.repo, self.md, self.root, self.repo_url, self.page = repo, md, root, repo_url, page

    def _inline(self, text: str) -> str:
        """Render one line of the page author's Markdown for use inside a widget.

        Args:
            text: Markdown, e.g. "Which register holds `n`?".

        Returns:
            HTML on one line.
        """
        return _one_line(render_inline(self.md, str(text), self.root, self.repo_url))

    # ------------------------------------------------------ assembly text

    def runtime_text(self, symbol: str, around: str | None = None, context: int = DEFAULT_CONTEXT) -> str:
        """Return one runtime helper's source as plain text.

        Args:
            symbol: A `.globl` symbol of `runtime.s`.
            around: A regular expression; keep only matching lines and their context.
            context: Lines kept either side of each match.

        Returns:
            The assembly text.
        """
        text = self.repo.runtime_excerpt(symbol).text
        return cut_around(text, around, context) if around else text

    def emit_text(self, path: str, label: str | None = None, around: str | None = None,
                  context: int = DEFAULT_CONTEXT) -> str:
        """Return the assembly the frontend emits for a program, as plain text.

        Args:
            path: The program, relative to the repository root.
            label: Keep only this label's block (e.g. "main_main", "fn_fib", ".Lbody_fn_fib").
            around: A regular expression; keep only matching lines and their context
                (applied after `label`).
            context: Lines kept either side of each match.

        Returns:
            The assembly text.
        """
        text = self.repo.emitted(path)
        if label:
            text, _ = cut_label(text, label)
        return cut_around(text, around, context) if around else text

    # ----------------------------------------------------------- listings

    def runtime(self, symbol: str, around: str | None = None, context: int = DEFAULT_CONTEXT) -> str:
        """Show one runtime helper, cut from `runtime.s` with its comment block.

        Args:
            symbol: A `.globl` symbol of `runtime.s`, e.g. "int_add".
            around: A regular expression; keep only matching lines and their context.
            context: Lines kept either side of each match.

        Returns:
            A listing headed "runtime.s · symbol", linked to those lines on GitHub.
        """
        excerpt = self.repo.runtime_excerpt(symbol)
        if around:
            excerpt = Excerpt(cut_around(excerpt.text, around, context), excerpt.path, excerpt.first, excerpt.last)
        return listing(excerpt, ASM_LEXER, self.repo_url, symbol)

    def emit(self, path: str, label: str | None = None, around: str | None = None,
             context: int = DEFAULT_CONTEXT) -> str:
        """Show the assembly the real frontend and codegen emit for a program.

        Args:
            path: The program, relative to the repository root, e.g. "tests/mvp/pass_fn_fib.py".
            label: Keep only this label's block.
            around: A regular expression; keep only matching lines and their context.
            context: Lines kept either side of each match.

        Returns:
            A listing headed by the program's path and "emitted", linked to the program.
        """
        text = self.emit_text(path, label, around, context)
        title = "emitted" + (f" · {label}" if label else "")
        return listing(Excerpt(text, self.repo.file(path).path), ASM_LEXER, self.repo_url, title)

    def pydef(self, path: str, qualname: str) -> str:
        """Show one Python function or class from the repository.

        Args:
            path: A Python file relative to the repository root, e.g. "src/aython/codegen.py".
            qualname: The dotted name inside the module, e.g. "generate" or "Frame".

        Returns:
            A listing headed "path · qualname", linked to those lines on GitHub.
        """
        return listing(self.repo.python_def(path, qualname), PYTHON_LEXER, self.repo_url, qualname)

    def pyfile(self, path: str, lines: str | None = None) -> str:
        """Show a whole Python file, or a range of its lines.

        Args:
            path: The file, relative to the repository root.
            lines: "a-b" (1-based, inclusive), or None for the whole file.

        Returns:
            A listing headed by the path.
        """
        return listing(self.repo.file(path, lines), PYTHON_LEXER, self.repo_url)

    def asmfile(self, path: str, lines: str | None = None) -> str:
        """Show a whole assembly file, or a range of its lines.

        Args:
            path: The file, relative to the repository root, e.g. "parser/dump.s".
            lines: "a-b" (1-based, inclusive), or None for the whole file.

        Returns:
            A listing headed by the path.
        """
        return listing(self.repo.file(path, lines), ASM_LEXER, self.repo_url)

    def python_output(self, path: str, allow_error: bool = False) -> str:
        """Return what CPython prints for a corpus program, captured at build time.

        For a `pass` program the judge requires the ELF's stdout to be byte-identical,
        so this is also what the ELF prints.

        Args:
            path: The program, relative to the repository root, inside `tests/mvp/`.
            allow_error: Accept a non-zero exit (an `error:` program); otherwise one stops the build.

        Returns:
            The stdout text without its final newline, for a ```` ```text ```` fence.
        """
        stdout, code = self.repo.python_stdout(path)
        if code != 0 and not allow_error:
            raise SourceError(f"{path}: CPython exited {code}; pass allow_error=True if that is intended")
        return stdout.removesuffix("\n")

    # ------------------------------------------------------------ widgets

    def quiz(self, questions: list[dict], title: str = QUIZ_TITLE) -> str:
        """Write a multiple-choice quiz for the `quiz` widget.

        Args:
            questions: One dict per question: "q" (Markdown), "choices" (list of Markdown,
                at least two), "answer" (index of the right choice, from 0) and
                optionally "explain" (Markdown shown once the reader has answered).
            title: Heading shown above the questions.

        Returns:
            The widget element on one line, with the questions as JSON inside it and a
            plain list of them for readers without JavaScript.

        Raises:
            SourceError: If a question is malformed.
        """
        if not questions:
            raise SourceError("quiz: no questions")
        config, fallback = {"title": title, "questions": []}, []
        for number, question in enumerate(questions, 1):
            keys = set(question)
            if not QUIZ_REQUIRED <= keys <= QUIZ_KEYS:
                raise SourceError(f"quiz question {number}: keys {sorted(keys)}; needs {sorted(QUIZ_REQUIRED)}, "
                                  f"may add 'explain'")
            choices = list(question["choices"])
            answer = question["answer"]
            if len(choices) < MIN_CHOICES or not isinstance(answer, int) or not 0 <= answer < len(choices):
                raise SourceError(f"quiz question {number}: needs {MIN_CHOICES}+ choices and an answer index in range")
            entry = {"q": self._inline(question["q"]), "choices": [self._inline(c) for c in choices],
                     "answer": answer, "explain": self._inline(question.get("explain", ""))}
            config["questions"].append(entry)
            items = "".join(f"<li>{c}</li>" for c in entry["choices"])
            reveal = f"<details><summary>Answer</summary>{entry['choices'][answer]}. {entry['explain']}</details>"
            fallback.append(f"<li><p>{entry['q']}</p><ol type=\"a\">{items}</ol>{reveal}</li>")
        return (f'<div data-widget="quiz"><script type="application/json">{_json_script(config)}</script>'
                f'<p class="w-static-title">{escape(title)}</p><ol class="w-static">{"".join(fallback)}</ol></div>\n')

    def stepper(self, steps: list[dict], code: str | None = None, lang: str = ASM_LEXER,
                title: str | None = None, state_title: str = "State") -> str:
        """Write a step-through for the `stepper` widget.

        Args:
            steps: One dict per step: "label" (short Markdown, shown on the step's
                button), "note" (Markdown explaining the step), "lines" (line numbers in
                `code` to highlight, from 1: a list of ints or "a-b") and "state" (a dict
                of name to value, shown as a table; values that changed since the previous
                step are marked). All keys are optional except "note".
            code: A listing the steps walk through, e.g. `emit_text(...)`; None for none.
            lang: Pygments lexer for `code`.
            title: Heading above the stepper; None for none.
            state_title: Heading of the state table, e.g. "Registers".

        Returns:
            The widget element on one line, with its configuration as JSON inside it.

        Raises:
            SourceError: If a step is malformed or highlights a line `code` does not have.
        """
        if not steps:
            raise SourceError("stepper: no steps")
        code_lines = code.rstrip("\n").split("\n") if code else []
        config = {"title": title or "", "stateTitle": state_title,
                  "code": [highlight(line, lang).rstrip("\n") for line in code_lines], "steps": []}
        for number, step in enumerate(steps, 1):
            if not set(step) <= STEP_KEYS or "note" not in step:
                raise SourceError(f"stepper step {number}: keys {sorted(step)}; allowed {sorted(STEP_KEYS)}, "
                                  f"'note' required")
            lines = step.get("lines", [])
            if isinstance(lines, str):
                first, _, last = lines.partition("-")
                lines = list(range(int(first), int(last or first) + 1))
            if any(not 1 <= n <= len(code_lines) for n in lines):
                raise SourceError(f"stepper step {number}: lines {lines} outside the {len(code_lines)}-line code")
            config["steps"].append({
                "label": self._inline(step.get("label", "")),
                "note": self._inline(step["note"]),
                "lines": lines,
                "state": {str(k): str(v) for k, v in step.get("state", {}).items()},
            })
        notes = "".join(f"<li>{s['note']}</li>" for s in config["steps"])
        return (f'<div data-widget="stepper"><script type="application/json">{_json_script(config)}</script>'
                f'<ol class="w-static">{notes}</ol></div>\n')

    def as_dict(self) -> dict[str, Callable]:
        """Return the helpers by the names pages call them.

        Returns:
            A mapping for the page's Jinja context.
        """
        return {name: getattr(self, name) for name in (
            "runtime", "emit", "pydef", "pyfile", "asmfile", "python_output",
            "runtime_text", "emit_text", "quiz", "stepper")}
