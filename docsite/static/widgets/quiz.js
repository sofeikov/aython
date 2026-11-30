// A "Check yourself" quiz: multiple-choice questions, each revealing whether the
// answer was right and why once the reader picks one.
//
// Rules: none from the repository. It shows what the page wrote; the questions
// are the page author's, and the page that holds them is responsible for
// keeping them true to the code they ask about.
//
// Configuration, written by the page helper quiz([...]) (see docsite/README.md)
// as a <script type="application/json"> child:
//   {"title": "Check yourself",
//    "questions": [{"q": html, "choices": [html, ...], "answer": index, "explain": html}]}
// or, for a single question, data attributes on the element (plain text):
//   data-q="..." data-choices="first|second|third" data-answer="1" data-explain="..."
//
// Keyboard: every choice is a button (Tab to it, Enter or Space to answer);
// the verdict and explanation are announced through an aria-live region.

import { h, button, uid } from "./util.js";

export const css = `
.qz-title { font-weight: 700; font-size: 1rem; margin: 0 0 .9rem !important; }
.qz-q { border: 0; margin: 0 0 1.3rem; padding: 0 0 1.1rem; border-bottom: 1px solid var(--rule); min-width: 0; }
.qz-q:last-of-type { border-bottom: 0; margin-bottom: .4rem; padding-bottom: 0; }
.qz-stem { font-size: .98rem; font-weight: 600; line-height: 1.5; margin: 0 0 .6rem !important; display: flex; gap: .5rem; }
.qz-n { font-family: var(--mono); color: var(--accent); font-size: .85rem; flex: none; padding-top: .1rem; }
.qz-choices { display: grid; gap: .4rem; }
.qz-choice {
  display: flex; gap: .6rem; align-items: baseline; text-align: left; width: 100%;
  font: inherit; font-size: .9rem; line-height: 1.45; padding: .5rem .75rem; border-radius: 8px; cursor: pointer;
  border: 1px solid var(--rule-strong); background: var(--bg-raised); color: var(--ink);
}
.qz-choice:hover:not(:disabled) { border-color: var(--accent); }
.qz-choice:disabled { cursor: default; }
.qz-choice .qz-letter { font-family: var(--mono); font-size: .78rem; color: var(--muted); flex: none; }
.qz-choice code { white-space: normal; }
.qz-choice.right { border-color: var(--good); background: var(--good-soft); }
.qz-choice.wrong { border-color: var(--bad); background: var(--bad-soft); }
.qz-choice.dim { opacity: .55; }
.qz-feedback:empty { display: none; }
.qz-feedback { margin: .7rem 0 0 !important; font-size: .88rem; line-height: 1.55; padding: .6rem .8rem; border-radius: 8px; background: var(--panel); }
.qz-feedback b { margin-right: .3rem; }
.qz-feedback.right b { color: var(--good); }
.qz-feedback.wrong b { color: var(--bad); }
.qz-again { margin-top: .6rem; }
.qz-score { font-size: .84rem; color: var(--muted); margin: .6rem 0 0 !important; }
`;

const LETTERS = "abcdefghijklmnopqrstuvwxyz";

// Reads a single question from data attributes, for the short form.
function fromAttributes(el) {
  const text = (s) => h("span", { text: s }).outerHTML;
  return {
    title: el.dataset.title || "Check yourself",
    questions: [{
      q: text(el.dataset.q),
      choices: (el.dataset.choices || "").split("|").map(text),
      answer: Number(el.dataset.answer),
      explain: el.dataset.explain ? text(el.dataset.explain) : "",
    }],
  };
}

function question(q, number, onAnswer) {
  const feedbackId = uid("qz");
  const stemId = uid("qz");
  const feedback = h("p", { class: "qz-feedback", id: feedbackId, "aria-live": "polite" });
  const stem = h("p", { class: "qz-stem", id: stemId }, h("span", { class: "qz-n", "aria-hidden": "true" }, `${number}.`),
    h("span", { html: q.q }));
  const choices = q.choices.map((choice, i) =>
    h("button", { type: "button", class: "qz-choice", "aria-describedby": feedbackId },
      h("span", { class: "qz-letter", "aria-hidden": "true" }, `${LETTERS[i]})`), h("span", { html: choice })));
  let again;
  const reset = () => {
    for (const c of choices) { c.disabled = false; c.className = "qz-choice"; c.removeAttribute("aria-pressed"); }
    feedback.className = "qz-feedback";
    feedback.innerHTML = "";
    again.hidden = true;
    onAnswer(number, null);
    choices[0].focus();
  };
  again = button("Try again", reset, "qz-again");
  again.hidden = true;
  choices.forEach((c, i) => c.addEventListener("click", () => {
    const right = i === q.answer;
    choices.forEach((other, j) => {
      other.disabled = true;
      other.classList.toggle("right", j === q.answer);
      other.classList.toggle("wrong", j === i && !right);
      other.classList.toggle("dim", j !== i && j !== q.answer);
    });
    c.setAttribute("aria-pressed", "true");
    feedback.className = `qz-feedback ${right ? "right" : "wrong"}`;
    feedback.innerHTML = `<b>${right ? "Right." : `Not quite: the answer is ${LETTERS[q.answer]}.`}</b>${q.explain || ""}`;
    again.hidden = right;
    onAnswer(number, right);
    if (!right) again.focus();
  }));
  return h("div", { class: "qz-q" },
    stem, h("div", { class: "qz-choices", role: "group", "aria-labelledby": stemId }, choices),
    feedback, again);
}

export default function mount(el, config) {
  const quiz = config && config.questions ? config : fromAttributes(el);
  const results = new Map();
  const score = h("p", { class: "qz-score", "aria-live": "polite" });
  const update = (number, right) => {
    if (right === null) results.delete(number); else results.set(number, right);
    const answered = results.size;
    const correct = [...results.values()].filter(Boolean).length;
    score.textContent = answered ? `${correct} of ${quiz.questions.length} answered right.` : "";
  };
  el.append(
    h("p", { class: "qz-title" }, quiz.title || "Check yourself"),
    ...quiz.questions.map((q, i) => question(q, i + 1, update)),
    score,
  );
}
