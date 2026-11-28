# mvp: pass
print([i * 2 for i in [1, 2, 3]])
print([i for i in [1, 2, 3, 4] if i > 2])
print([a + b for a, b in [(1, 2), (3, 4)]])
print({k: k * 2 for k in [1, 2]})
print({k: v for k, v in [(1, 2), (3, 4)] if v > 2})
print([c for c in "abc"])
print({k: 1 for k in {"b": 2, "a": 1}})
s = [x for x in range(5)]
print(s)
t = [y for y in [1, 2]]
print(t)
