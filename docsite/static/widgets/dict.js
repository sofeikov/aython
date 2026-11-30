// An aython dict, live: type keys in, delete them, look them up, and watch the
// two buffers runtime.s keeps behind a dict's 48-byte header.
//
//   indices  `cap` 8-byte slots. 0 is empty; n means "entry n-1". A key's home
//            bucket is hash & (cap - 1); a probe walks forward one bucket at a
//            time, wrapping, until it finds the key or an empty slot.
//   entries  `cap` 24-byte slots (hash, key, value), dense, in insertion order.
//            Printing and iteration walk this array front to back.
//
// The rules are runtime.s's, not a textbook's, and this file must change when
// they do:
//   hashes   obj_hash: an int hashes to itself (-1 becomes -2), True/False to
//            1/0, None to a fixed constant, a str to 64-bit FNV-1a over its
//            bytes (obj_hash_str; -1 becomes -2). The constants come from
//            data/runtime_tour.json, parsed from those instructions.
//   lookup   dict_lookup: linear probe from hash & mask; a slot whose stored
//            hash and key compare equal (obj_eq: 1 == True) is a hit; an empty
//            slot is a miss.
//   insert   obj_setitem (dict path): if len == cap, dict_grow first (double
//            cap, rehash every entry in order with the same linear probe);
//            then dict_lookup; a hit replaces the value in place, a miss runs
//            dict_insert_fresh (first empty slot from the home bucket, entry
//            appended at position len).
//   delete   dict_remove_at: drop the entry, shift the later entries down one,
//            clear the whole index and re-insert every entry from scratch.
//            Capacity never shrinks.
//   full     Growth waits until an insert finds len == cap, so after the 8th
//            key of a fresh dict every index slot is taken. A lookup that
//            misses then never meets an empty slot: dict_lookup has no other
//            exit, and the figure stops after one full lap and says so.
//
// Data: data/runtime_tour.json ("dict": initial_cap, fnv_basis, fnv_prime,
// none_hash, minus_one_hash). Attributes: none.
// Keyboard: every control is a native input or button; Enter in the key or
// value box runs `d[k] = v`.

import { h, button, stat, loadData, uid } from "./util.js";

// A u64 as BigInt, and the two's-complement mask that keeps arithmetic in 64 bits.
const U64 = (1n << 64n) - 1n;
// The i64 range an aython int holds.
const I64_MIN = -(1n << 63n), I64_MAX = (1n << 63n) - 1n;
// Bytes in a dict header, an index slot and an entry (runtime.s dict_new, dict_grow).
const INDEX_BYTES = 8;
// What the figure shows when it opens: a key that will collide and a few others.
const START_KEYS = [["'a'", "1"], ["9", "2"], ["1", "3"], ["None", "4"]];
// Integer keys that share a home bucket in an 8-slot table.
const COLLIDE_KEYS = ["17", "25", "33"];

export const css = `
.dc-form { display: flex; flex-wrap: wrap; gap: .5rem .8rem; align-items: center; margin-bottom: .9rem; }
.dc-form label { display: inline-flex; align-items: center; gap: .4rem; }
.dc-form input { font-family: var(--mono); font-size: .86rem; width: 7.5rem; padding: .34rem .5rem; border-radius: 8px; border: 1px solid var(--rule-strong); background: var(--bg-raised); color: var(--ink); }
.dc-row-label { font-family: var(--mono); font-size: .74rem; color: var(--muted); margin: .9rem 0 .35rem; }
.dc-slot { display: flex; flex-direction: column; align-items: center; gap: 2px; }
.dc-slot small { font-family: var(--mono); font-size: .6rem; color: var(--muted); }
.dc-slot .cell { position: relative; }
.dc-slot .cell b { position: absolute; top: -.55rem; right: -.4rem; font-size: .58rem; font-weight: 700; background: var(--accent); color: var(--bg); border-radius: 6px; padding: 0 .22rem; line-height: 1.1rem; }
.dc-table { border-collapse: collapse; font-family: var(--mono); font-size: .76rem; min-width: 100%; }
.dc-table th { text-align: left; font-family: var(--sans); font-size: .7rem; font-weight: 650; color: var(--muted); padding: .25rem .6rem; border-bottom: 1px solid var(--rule); }
.dc-table td { padding: .22rem .6rem; border-bottom: 1px solid var(--rule); white-space: nowrap; }
.dc-table tr.empty td { color: var(--muted); opacity: .55; }
.dc-table tr.on td { background: var(--accent-soft); }
.dc-print { font-family: var(--mono); font-size: .82rem; background: var(--code-bg); border: 1px solid var(--rule); border-radius: 8px; padding: .5rem .7rem; margin-top: .9rem; overflow-x: auto; white-space: pre; }
`;

// ------------------------------------------------------------------ keys

// Parses a Python literal the subset admits as a dict key: an int, a quoted
// ASCII str, True, False or None. Returns {type, v, text} or throws Error.
export function parseKey(source) {
  const t = source.trim();
  if (/^-?\d+$/.test(t)) {
    const v = BigInt(t);
    if (v < I64_MIN || v > I64_MAX) throw new Error("aython ints are 64-bit: that literal is out of range");
    return { type: "int", v };
  }
  if (t === "True" || t === "False") return { type: "bool", v: t === "True" ? 1n : 0n };
  if (t === "None") return { type: "none", v: 0n };
  const m = /^(['"])(.*)\1$/s.exec(t);
  if (m) {
    const s = m[2];
    if (/[^\x00-\x7f]/.test(s)) throw new Error("strs are ASCII only: the frontend refuses that literal");
    if (s.includes("\\")) throw new Error("this figure takes no backslash escapes; type the characters themselves");
    return { type: "str", v: s };
  }
  throw new Error("write an int, a quoted string, True, False or None");
}

// The repr aython prints for a key or value (print_repr / print_quoted rules).
export function pyRepr(k) {
  if (k.type === "int") return k.v.toString();
  if (k.type === "bool") return k.v ? "True" : "False";
  if (k.type === "none") return "None";
  const s = k.v;
  const q = s.includes("'") && !s.includes('"') ? '"' : "'";
  let out = q;
  for (const ch of s) {
    const c = ch.charCodeAt(0);
    if (ch === "\\" || ch === q) out += "\\" + ch;
    else if (ch === "\n") out += "\\n";
    else if (ch === "\r") out += "\\r";
    else if (ch === "\t") out += "\\t";
    else if (c < 32 || c >= 127) out += "\\x" + c.toString(16).padStart(2, "0");
    else out += ch;
  }
  return out + q;
}

// obj_hash, as a u64 BigInt. consts: data/runtime_tour.json's "dict".
export function hashKey(k, consts) {
  const minusOne = BigInt.asUintN(64, -1n);
  const fix = BigInt.asUintN(64, BigInt(consts.minus_one_hash));
  if (k.type === "int") {
    const hv = BigInt.asUintN(64, k.v);
    return hv === minusOne ? fix : hv;
  }
  if (k.type === "bool") return k.v;
  if (k.type === "none") return BigInt(consts.none_hash);
  // obj_hash_str: xor the byte into the low byte, multiply by the prime, mod 2^64.
  let hv = BigInt(consts.fnv_basis);
  const prime = BigInt(consts.fnv_prime);
  for (let i = 0; i < k.v.length; i++) {
    hv = ((hv ^ BigInt(k.v.charCodeAt(i))) * prime) & U64;
  }
  return hv === minusOne ? fix : hv;
}

// obj_eq on two keys: numbers by value (1 == True), strs by bytes, None by identity.
export function keysEqual(a, b) {
  const numeric = (k) => k.type === "int" || k.type === "bool";
  if (numeric(a) && numeric(b)) return a.v === b.v;
  if (a.type === "str" && b.type === "str") return a.v === b.v;
  return a.type === "none" && b.type === "none";
}

// ------------------------------------------------------------------ the dict

// dict_new: an empty dict with `cap` index slots and `cap` entry slots.
export function newDict(cap) {
  return { cap, indices: new Array(cap).fill(0), entries: [] };
}

// The first empty index slot from hash's home bucket (the probe in
// dict_insert_fresh, dict_grow and dict_remove_at). Returns {bucket, probes}.
function firstEmpty(d, hv) {
  const mask = BigInt(d.cap - 1);
  let b = Number(hv & mask);
  const probes = [b];
  while (d.indices[b] !== 0) {
    b = (b + 1) & (d.cap - 1);
    probes.push(b);
  }
  return { bucket: b, probes };
}

// Rebuilds the index from the dense entries, in order (dict_grow, dict_remove_at).
function rebuild(d) {
  d.indices = new Array(d.cap).fill(0);
  d.entries.forEach((e, n) => { d.indices[firstEmpty(d, e.hash).bucket] = n + 1; });
}

// dict_lookup. Returns {entry: dense index or -1, probes: buckets visited,
// endless: true when a full table made the probe lap without an exit}.
export function lookup(d, k, consts) {
  const hv = hashKey(k, consts);
  let b = Number(hv & BigInt(d.cap - 1));
  const probes = [];
  for (let step = 0; step < d.cap; step++) {
    probes.push(b);
    const slot = d.indices[b];
    if (slot === 0) return { entry: -1, probes, endless: false, hash: hv };
    const e = d.entries[slot - 1];
    if (e.hash === hv && keysEqual(e.key, k)) return { entry: slot - 1, probes, endless: false, hash: hv };
    b = (b + 1) & (d.cap - 1);
  }
  return { entry: -1, probes, endless: true, hash: hv };
}

// obj_setitem on a dict. Returns a report of what happened.
export function setItem(d, k, value, consts) {
  let grew = null;
  if (d.entries.length === d.cap) {
    grew = d.cap;
    d.cap *= 2;
    rebuild(d);
  }
  const found = lookup(d, k, consts);
  if (found.entry >= 0) {
    d.entries[found.entry].value = value;
    return { op: "replace", grew, probes: found.probes, entry: found.entry, hash: found.hash };
  }
  const { bucket, probes } = firstEmpty(d, found.hash);
  d.entries.push({ hash: found.hash, key: k, value });
  d.indices[bucket] = d.entries.length;
  return { op: "insert", grew, probes, entry: d.entries.length - 1, hash: found.hash };
}

// obj_delitem on a dict: KeyError on a miss, else dict_remove_at.
export function delItem(d, k, consts) {
  const found = lookup(d, k, consts);
  if (found.entry < 0) return { op: found.endless ? "endless" : "keyerror", probes: found.probes, hash: found.hash };
  d.entries.splice(found.entry, 1);
  rebuild(d);
  return { op: "delete", probes: found.probes, entry: found.entry, hash: found.hash };
}

// What print(d) writes (aython_print_obj, po_dict).
export function printDict(d) {
  return "{" + d.entries.map((e) => `${pyRepr(e.key)}: ${pyRepr(e.value)}`).join(", ") + "}";
}

// ------------------------------------------------------------------ drawing

function hex64(v) {
  return "0x" + v.toString(16).padStart(16, "0");
}

export default async function mount(el) {
  const data = await loadData("runtime_tour");
  const consts = data.dict;
  let d = newDict(consts.initial_cap);
  let last = null;

  const keyId = uid("dc-key"), valId = uid("dc-val");
  const keyBox = h("input", { id: keyId, type: "text", value: "'b'", spellcheck: "false", autocomplete: "off" });
  const valBox = h("input", { id: valId, type: "text", value: "5", spellcheck: "false", autocomplete: "off" });
  const verdict = h("p", { class: "w-verdict", "aria-live": "polite" }, "");
  const sLen = stat("len (offset +16)"), sCap = stat("cap (offset +24)"), sBytes = stat("buffer bytes", "accent"), sProbe = stat("buckets probed");
  const indexRow = h("div", { class: "cells", role: "list" });
  const tableBody = h("tbody");
  const printed = h("div", { class: "dc-print", "aria-label": "what print(d) writes" });

  function say(text, kind) {
    verdict.className = `w-verdict ${kind || ""}`.trim();
    verdict.textContent = text;
  }

  function read(box) {
    try { return parseKey(box.value); } catch (err) { say(err.message, "bad"); return null; }
  }

  function draw() {
    const probed = last ? last.probes : [];
    const hot = last && last.entry !== undefined ? last.entry : -1;
    const mask = d.cap - 1;
    indexRow.replaceChildren(...d.indices.map((slot, b) => {
      const order = probed.indexOf(b);
      let cls = slot ? "cell" : "cell ghost";
      if (order >= 0) cls += last.op === "keyerror" || last.op === "endless" || last.op === "miss" ? " bad" : " accent";
      const label = `bucket ${b}: ${slot ? `entry ${slot - 1}` : "empty"}${order >= 0 ? `, probe ${order + 1}` : ""}`;
      return h("div", { class: "dc-slot", role: "listitem", "aria-label": label },
        h("div", { class: cls }, slot ? String(slot) : "0", order >= 0 ? h("b", {}, String(order + 1)) : null),
        h("small", {}, String(b)));
    }));
    const rows = [];
    for (let n = 0; n < d.cap; n++) {
      const e = d.entries[n];
      if (!e) {
        rows.push(h("tr", { class: "empty" }, h("td", {}, String(n)), h("td", {}, "–"), h("td", {}, ""), h("td", {}, ""), h("td", {}, "")));
        continue;
      }
      rows.push(h("tr", { class: n === hot ? "on" : "" },
        h("td", {}, String(n)), h("td", {}, hex64(e.hash)), h("td", {}, String(Number(e.hash & BigInt(mask)))),
        h("td", {}, pyRepr(e.key)), h("td", {}, pyRepr(e.value))));
    }
    tableBody.replaceChildren(...rows);
    printed.textContent = `>>> print(d)\n${printDict(d)}`;
    sLen.set(String(d.entries.length));
    sCap.set(String(d.cap));
    sBytes.set(String(d.cap * (INDEX_BYTES + consts.entry_bytes)));
    sProbe.set(probed.length ? String(probed.length) : "–");
  }

  function doSet() {
    const k = read(keyBox), v = read(valBox);
    if (!k || !v) return;
    last = setItem(d, k, v, consts);
    const grow = last.grew ? `len == cap (${last.grew}) before the insert, so dict_grow doubled cap to ${d.cap} and re-inserted every entry. ` : "";
    if (last.op === "replace") say(`${grow}d[${pyRepr(k)}] already existed: the value is replaced in entry ${last.entry}, which keeps its place in the order.`, "accent");
    else say(`${grow}Home bucket ${last.probes[0]}; ${last.probes.length > 1 ? `taken, so the probe walked to bucket ${last.probes[last.probes.length - 1]}` : "it was empty"}. The entry goes to slot ${last.entry}, the end of the dense array.`, "accent");
    draw();
  }

  function doLookup() {
    const k = read(keyBox);
    if (!k) return;
    const found = lookup(d, k, consts);
    last = { op: found.entry >= 0 ? "hit" : found.endless ? "endless" : "miss", probes: found.probes, entry: found.entry };
    if (found.entry >= 0) say(`${pyRepr(k)} in d is True: found in entry ${found.entry} after ${found.probes.length} probe${found.probes.length > 1 ? "s" : ""}.`, "good");
    else if (found.endless) say(`Every index slot is taken (len == cap == ${d.cap}) and none holds ${pyRepr(k)}. dict_lookup only stops at a hit or an empty slot, so in runtime.s this lookup never returns. The figure stopped after one lap.`, "bad");
    else say(`${pyRepr(k)} in d is False: the probe reached an empty slot at bucket ${found.probes[found.probes.length - 1]}.`, "bad");
    draw();
  }

  function doDelete() {
    const k = read(keyBox);
    if (!k) return;
    last = delItem(d, k, consts);
    if (last.op === "delete") say(`Entry ${last.entry} removed, later entries shifted down one, and the whole index rebuilt from the dense array, so no tombstone is ever needed. cap stays ${d.cap}.`, "accent");
    else if (last.op === "endless") say(`The table is full and ${pyRepr(k)} is absent: this del would never finish in runtime.s (see "k in d").`, "bad");
    else say(`KeyError: the probe for ${pyRepr(k)} reached an empty slot.`, "bad");
    draw();
  }

  function load(pairs) {
    d = newDict(consts.initial_cap);
    for (const [ks, vs] of pairs) setItem(d, parseKey(ks), parseKey(vs), consts);
    last = null;
  }

  function reset() {
    load(START_KEYS);
    say("A dict with four keys. Try d['b'] = 5, then the presets.", "");
    draw();
  }

  function fill() {
    load(Array.from({ length: consts.initial_cap }, (_, i) => [String(i * 3), String(i)]));
    keyBox.value = "100";
    say(`Eight keys in an eight-slot table: no insert has yet found len == cap, so the dict has not grown. Now try "k in d" with the key 100.`, "");
    draw();
  }

  function collide() {
    load(START_KEYS);
    for (const k of COLLIDE_KEYS) last = setItem(d, parseKey(k), parseKey("0"), consts);
    keyBox.value = COLLIDE_KEYS[COLLIDE_KEYS.length - 1];
    say(`17, 25 and 33 all have home bucket 1 in an eight-slot table (n & 7), as do 9 and 1. Each later one walks further. The badges show the last insert's probe order.`, "accent");
    draw();
  }

  const onEnter = (ev) => { if (ev.key === "Enter") { ev.preventDefault(); doSet(); } };
  keyBox.addEventListener("keydown", onEnter);
  valBox.addEventListener("keydown", onEnter);

  el.append(
    h("div", { class: "dc-form" },
      h("label", { for: keyId }, h("span", { class: "w-label" }, "key"), keyBox),
      h("label", { for: valId }, h("span", { class: "w-label" }, "value"), valBox),
      button("d[k] = v", doSet, "primary"), button("k in d", doLookup), button("del d[k]", doDelete)),
    h("div", { class: "w-controls" },
      h("span", { class: "w-label" }, "presets"), button("Reset", reset), button("Fill to 8", fill), button("Collide", collide)),
    h("div", { class: "w-stage" },
      h("div", { class: "dc-row-label" }, "indices  (bucket below, entry number + 1 inside, 0 = empty)"),
      indexRow,
      h("div", { class: "dc-row-label" }, "entries  (dense, insertion order: hash, key, value; 24 bytes each)"),
      h("table", { class: "dc-table" },
        h("thead", {}, h("tr", {}, h("th", {}, "slot"), h("th", {}, "hash"), h("th", {}, "home bucket"), h("th", {}, "key"), h("th", {}, "value"))),
        tableBody)),
    printed,
    h("div", { class: "w-readout" }, sLen, sCap, sBytes, sProbe),
    verdict,
    h("div", { class: "w-legend" }, h("span", {}, h("i", { class: "accent" }), "probed this step"), h("span", {}, h("i", { class: "bad" }), "probed, not found")),
  );
  reset();
}
