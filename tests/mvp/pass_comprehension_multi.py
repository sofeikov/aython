# mvp: pass
a = [[1, 2], [3]]
print([y for x in a for y in x])
print([y for x in a for y in x if y > 1])
print([y for x in a if x for y in x if y < 3])
print({y: y * 2 for x in a for y in x})
print({y: 1 for x in a for y in x if y > 1})
print({y for x in a for y in x})
print({y for x in a for y in x if y > 2})
pairs = [[(1, 2)], [(3, 4)]]
print([w for p in pairs for v, w in p])
print({k: w for p in pairs for k, w in p})
print({w for p in pairs for v, w in p})
print([b + c for b in [1, 2] for c in [10, 20]])
print({k: v for k, v in [(1, 10), (1, 20), (2, 30)]})
print([y for x in range(3) for y in range(x, x + 2)])
