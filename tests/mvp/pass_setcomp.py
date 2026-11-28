# mvp: pass
print({x for x in [1, 2, 2, 3]})
print({x * 2 for x in [1, 2, 3]})
print({x for x in [1, 2, 3, 4] if x > 2})
print({x % 3 for x in range(9)})
print({x for x in [1, True, 1.0]})
print({t for t in [1.5, 2.5, 1.5]})
print({(a, b) for a in [1, 2] for b in [3]})
print({None for x in [1, 2]})
s = {c for c in "ab"}
print(len(s))
print("a" in s)
print(sorted({x * x for x in range(5)}))
ks = {k for k in {"b": 2, "a": 1}}
print(len(ks))
print("a" in ks)
