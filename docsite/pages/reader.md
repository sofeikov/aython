# Reading the assembly

Pick a program below. Left is the Python you wrote. Middle is the assembly the current frontend emits for it — one flat `main_main`, every ownership transfer an explicit `call`. Right is the runtime helpers it exercises, cut out of the actual `runtime.s` at site-build time (the build fails if a quoted symbol disappears, so this page can never describe code that no longer exists).

<div id="reader">
  <label for="example">Program:</label>
  <select id="example"></select>
  <div class="panes">
    <div class="pane"><h2>Python</h2><div id="pane-python"></div></div>
    <div class="pane"><h2>Generated assembly</h2><div id="pane-asm"></div></div>
    <div class="pane"><h2>Runtime helpers</h2><div id="pane-helpers"></div></div>
  </div>
</div>

## How to read a helper

Every helper borrows its inputs and returns a new owned reference (or nothing). `list_append` keeps its own incref of the stored item; `obj_getitem` hands you an increfed element you own; comparisons return immortal `True`/`False` singletons that need no decref. Small ints (-5 to 256) are immortal singletons too, returned directly instead of allocated. The object layout both sides agree on:

```text
int   (24 bytes): +0 refcnt:i64 | +8 type:ptr | +16 value:i64
str   (32 bytes): +0 refcnt:i64 | +8 type:ptr | +16 len | +24 bytes:ptr
list  (40 bytes): +0 refcnt:i64 | +8 type:ptr | +16 len | +24 cap | +32 items:ptr
dict  (48 bytes): +0 refcnt:i64 | +8 type:ptr | +16 len | +24 cap | +32 index:ptr | +40 entries:ptr
range (48 bytes): +0 refcnt:i64 | +8 type:ptr | +16 len | +24 start | +32 step | +40 stop
```

`main` mmaps one 64 MiB arena via libc, calls `main_main`, returns 0. Integer overflow aborts (`OverflowError`); negative or past-the-end indexing aborts (`IndexError`); anything outside the subset never reaches assembly — the frontend refuses it with `aython: unsupported: ...`.
