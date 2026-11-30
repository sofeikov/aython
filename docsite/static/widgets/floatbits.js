// A double, three ways: its 64 IEEE-754 bits, the 24-byte box aython keeps it
// in, and the text aython prints for it.
//
// Type a float literal (1e16, 0.1, -0.0, 1e400, 5e-324) or the payload's bits
// as hex (0x7ff8000000000001). The figure splits the bits into sign, exponent
// and mantissa, draws the box float_new fills, and spells the value the way
// print_float does:
//
//   special  print_float: exponent field all ones is inf/-inf (mantissa 0) or
//            nan (any other mantissa; the sign is dropped, like CPython); a
//            zero exponent and mantissa is 0.0 or -0.0.
//   digits   ryu_d2d: the shortest decimal digits M (and exponent e, value =
//            M * 10^e) that read back as the same double. This figure takes
//            them from JavaScript's Number.prototype.toExponential(), which
//            the language defines as the same shortest round-trip digits.
//   layout   format_float: decpt = e + digits(M); fixed notation when
//            sci_max_decpt < decpt <= fixed_max_decpt (-4 and 16, parsed from
//            format_float's two compares into data/runtime_tour.json),
//            otherwise d.ddd e+XX with at least two exponent digits.
//
// It must change when print_float, ryu_d2d or format_float change. The page
// says how the digit source was checked against CPython.
//
// Data: data/runtime_tour.json ("float": fixed_max_decpt, sci_max_decpt,
// box_bytes, tag). Attributes: data-value, the literal to open on.
// Keyboard: the text box (Enter applies), and buttons for the examples.

import { h, button, loadData, uid } from "./util.js";

// Field widths of an IEEE-754 double, in bits.
const SIGN_BITS = 1, EXP_BITS = 11, MANT_BITS = 52;
const EXP_ALL_ONES = (1 << EXP_BITS) - 1;
// The exponent bias: a normal value is 1.m * 2^(field - 1023).
const EXP_BIAS = 1023;
const MANT_MASK = (1n << 52n) - 1n;
// The NaN an SSE instruction produces from non-NaN inputs (Intel's "QNaN
// floating-point indefinite").
const X86_DEFAULT_NAN = 0xfff8000000000000n;
// The examples offered as buttons: each lands on a different rule.
const EXAMPLES = ["0.1", "1e16", "1e15", "0.0001", "1e-05", "123456789.125", "-0.0", "1e400", "1e400 - 1e400", "5e-324", "0xfff8000000000001"];
// What the figure opens on.
const START = "1e16";

export const css = `
.fb-form { display: flex; flex-wrap: wrap; gap: .5rem .8rem; align-items: center; margin-bottom: .7rem; }
.fb-form input { font-family: var(--mono); font-size: .9rem; width: 13rem; max-width: 100%; padding: .36rem .55rem; border-radius: 8px; border: 1px solid var(--rule-strong); background: var(--bg-raised); color: var(--ink); }
.fb-examples { display: flex; flex-wrap: wrap; gap: .35rem; margin-bottom: 1rem; }
.fb-examples .w-btn { font-family: var(--mono); font-size: .76rem; padding: .25rem .5rem; }
.fb-bits { display: flex; flex-wrap: wrap; gap: 2px; font-family: var(--mono); font-size: .72rem; }
.fb-bits span { width: .95rem; text-align: center; border-radius: 3px; padding: .12rem 0; }
.fb-bits .s { background: var(--bad-soft); color: var(--bad); }
.fb-bits .e { background: var(--py-soft); color: var(--py); }
.fb-bits .m { background: var(--accent-soft); color: var(--accent); }
.fb-fields { display: grid; grid-template-columns: repeat(auto-fit, minmax(11rem, 1fr)); gap: .5rem; margin: .7rem 0 1rem; font-size: .82rem; }
.fb-fields div { background: var(--panel); border-radius: 8px; padding: .45rem .6rem; }
.fb-fields b { display: block; font-size: .7rem; text-transform: uppercase; letter-spacing: .05em; color: var(--muted); }
.fb-fields code { font-family: var(--mono); font-size: .8rem; word-break: break-all; }
.fb-box { border-collapse: collapse; font-family: var(--mono); font-size: .78rem; margin: .3rem 0 1rem; }
.fb-box td { border: 1px solid var(--rule-strong); padding: .3rem .6rem; white-space: nowrap; }
.fb-box td:first-child { color: var(--muted); }
.fb-box td:last-child { white-space: normal; font-family: var(--sans); color: var(--muted); min-width: 12rem; }
.fb-out { display: grid; grid-template-columns: max-content 1fr; gap: .3rem .9rem; align-items: baseline; font-size: .86rem; }
.fb-out .big { font-family: var(--mono); font-size: 1.15rem; font-weight: 700; color: var(--accent); word-break: break-all; }
.fb-out .js { font-family: var(--mono); color: var(--alt); word-break: break-all; }
`;

// ------------------------------------------------------------------ pure logic

// Reads a literal or hex bits into the payload as a u64 BigInt, or throws.
// "a - b" between two literals is allowed, for nan (1e400 - 1e400).
export function parseBits(text) {
  const t = text.trim().replace(/_/g, "");
  if (/^0x[0-9a-f]{1,16}$/i.test(t)) return BigInt(t);
  const diff = /^(\S+)\s*-\s*(\S+)$/.exec(t);
  const num = (s) => {
    if (!/^[+-]?(\d+\.?\d*|\.\d+)(e[+-]?\d+)?$/i.test(s)) throw new Error(`not a float literal: ${s}`);
    return Number(s);
  };
  const value = diff && !/^[+-]?[\d.]+e$/i.test(diff[1]) ? num(diff[1]) - num(diff[2]) : num(t);
  // float_sub's subsd returns x86's "default NaN" for inf - inf: sign set,
  // quiet bit set. JavaScript would hand back its own canonical NaN instead.
  if (Number.isNaN(value)) return X86_DEFAULT_NAN;
  const view = new DataView(new ArrayBuffer(8));
  view.setFloat64(0, value);
  return view.getBigUint64(0);
}

// The double a payload holds.
export function bitsToNumber(bits) {
  const view = new DataView(new ArrayBuffer(8));
  view.setBigUint64(0, bits);
  return view.getFloat64(0);
}

// Sign, exponent field and mantissa field of a payload.
export function fields(bits) {
  return {
    sign: Number(bits >> 63n),
    exp: Number((bits >> 52n) & BigInt(EXP_ALL_ONES)),
    mant: bits & MANT_MASK,
  };
}

// Shortest round-trip digits of a finite nonzero |x|: {digits, e} with
// value = digits * 10^e (ryu_d2d's M and e), from toExponential().
export function shortestDigits(x) {
  const m = /^(\d)(?:\.(\d+))?e([+-]\d+)$/.exec(Math.abs(x).toExponential());
  const digits = m[1] + (m[2] || "");
  const exp10 = Number(m[3]);
  return { digits, e: exp10 - (digits.length - 1) };
}

// What print_float writes for a payload. consts: data/runtime_tour.json's
// "float". Returns {text, path}: path names the rule that decided it.
export function reprBits(bits, consts) {
  const { sign, exp, mant } = fields(bits);
  const minus = sign ? "-" : "";
  if (exp === EXP_ALL_ONES) {
    return mant !== 0n ? { text: "nan", path: "nan" } : { text: `${minus}inf`, path: "inf" };
  }
  if (exp === 0 && mant === 0n) return { text: `${minus}0.0`, path: "zero" };
  const { digits, e } = shortestDigits(bitsToNumber(bits));
  const L = digits.length;
  const decpt = e + L;
  if (decpt > consts.fixed_max_decpt || decpt <= consts.sci_max_decpt) {
    const E = decpt - 1;
    const mag = String(Math.abs(E)).padStart(2, "0");
    const text = minus + digits[0] + (L > 1 ? "." + digits.slice(1) : "") + "e" + (E < 0 ? "-" : "+") + mag;
    return { text, path: "sci", digits, e, decpt };
  }
  let body;
  if (decpt <= 0) body = "0." + "0".repeat(-decpt) + digits;
  else if (decpt >= L) body = digits + "0".repeat(decpt - L) + ".0";
  else body = digits.slice(0, decpt) + "." + digits.slice(decpt);
  return { text: minus + body, path: "fixed", digits, e, decpt };
}

// ------------------------------------------------------------------ drawing

const hex = (v, width = 16) => "0x" + BigInt.asUintN(64, BigInt(v)).toString(16).padStart(width, "0");

function bitRow(bits) {
  const out = [];
  for (let i = 63; i >= 0; i--) {
    const bit = (bits >> BigInt(i)) & 1n;
    const cls = i === 63 ? "s" : i >= MANT_BITS ? "e" : "m";
    out.push(h("span", { class: cls, title: `bit ${i}` }, bit ? "1" : "0"));
  }
  return out;
}

function explain(bits, r, consts) {
  const { exp } = fields(bits);
  if (r.path === "nan") return "Exponent field all ones and a nonzero mantissa: a NaN. print_float writes nan whatever the sign and payload, as CPython does.";
  if (r.path === "inf") return "Exponent field all ones and a zero mantissa: an infinity. print_float spells it inf or -inf without calling Ryu.";
  if (r.path === "zero") return "Exponent and mantissa both zero. print_float writes 0.0, with a minus sign when bit 63 is set: -0.0 is a different double from 0.0.";
  const kind = exp === 0 ? "A subnormal (exponent field 0, no implicit leading 1)" : "A normal double";
  const why = r.path === "sci"
    ? `decpt = ${r.decpt}, outside ${consts.sci_max_decpt} < decpt <= ${consts.fixed_max_decpt}, so format_float uses scientific notation`
    : `decpt = ${r.decpt}, inside ${consts.sci_max_decpt} < decpt <= ${consts.fixed_max_decpt}, so format_float uses fixed notation`;
  return `${kind}. Ryu's shortest digits are M = ${r.digits}, e = ${r.e} (value = M × 10^${r.e}); ${r.digits.length} digit${r.digits.length > 1 ? "s" : ""} put the decimal point at decpt = e + ${r.digits.length} = ${r.decpt}. With ${why}.`;
}

export default async function mount(el) {
  const data = await loadData("runtime_tour");
  const consts = data.float;
  const inputId = uid("fb-in");
  const box = h("input", { id: inputId, type: "text", value: el.dataset.value || START, spellcheck: "false", autocomplete: "off" });
  const bitsEl = h("div", { class: "fb-bits", "aria-hidden": "true" });
  const fieldsEl = h("div", { class: "fb-fields" });
  const boxEl = h("tbody");
  const outEl = h("div", { class: "fb-out" });
  const note = h("p", { class: "w-note", "aria-live": "polite" });

  function show(text) {
    let bits;
    try { bits = parseBits(text); } catch (err) { note.textContent = err.message; return; }
    const f = fields(bits);
    const r = reprBits(bits, consts);
    const x = bitsToNumber(bits);
    bitsEl.replaceChildren(...bitRow(bits));
    const unbiased = f.exp === 0 ? `subnormal: 2^${1 - EXP_BIAS}` : f.exp === EXP_ALL_ONES ? "all ones: inf or nan" : `2^${f.exp - EXP_BIAS}`;
    fieldsEl.replaceChildren(
      h("div", {}, h("b", {}, `sign (${SIGN_BITS} bit)`), h("code", {}, f.sign ? "1: negative" : "0: positive")),
      h("div", {}, h("b", {}, `exponent (${EXP_BITS} bits)`), h("code", {}, `${f.exp} → ${unbiased}`)),
      h("div", {}, h("b", {}, `mantissa (${MANT_BITS} bits)`), h("code", {}, hex(f.mant, 13))));
    boxEl.replaceChildren(
      h("tr", {}, h("td", {}, "+0  refcnt"), h("td", {}, hex(1)), h("td", {}, "1: float_new hands the caller one reference")),
      h("tr", {}, h("td", {}, "+8  type"), h("td", {}, "&type_float"), h("td", {}, `a pointer to the tag quad ${consts.tag} ("float" in little-endian bytes)`)),
      h("tr", {}, h("td", {}, "+16 payload"), h("td", {}, hex(bits)), h("td", {}, "the double's bits, stored as they are")));
    outEl.replaceChildren(
      h("span", { class: "w-label" }, "aython prints"), h("span", { class: "big" }, r.text),
      h("span", { class: "w-label" }, "JS String(x)"), h("span", { class: "js" }, Object.is(x, -0) ? "0 (JavaScript drops the sign)" : String(x)));
    note.textContent = explain(bits, r, consts);
  }

  box.addEventListener("keydown", (ev) => { if (ev.key === "Enter") { ev.preventDefault(); show(box.value); } });
  el.append(
    h("div", { class: "fb-form" },
      h("label", { for: inputId, class: "w-label" }, "float literal or 0x bits"), box,
      button("Show", () => show(box.value), "primary")),
    h("div", { class: "fb-examples", role: "group", "aria-label": "examples" },
      EXAMPLES.map((ex) => button(ex, () => { box.value = ex; show(ex); }))),
    h("div", { class: "w-stage" },
      bitsEl,
      fieldsEl,
      h("div", { class: "w-label" }, `the ${consts.box_bytes}-byte box`),
      h("table", { class: "fb-box" }, boxEl)),
    outEl,
    note,
    h("div", { class: "w-legend" }, h("span", {}, h("i", { class: "bad" }), "sign"), h("span", {}, h("i", { class: "py" }), "exponent"), h("span", {}, h("i", { class: "accent" }), "mantissa")),
  );
  show(box.value);
}
