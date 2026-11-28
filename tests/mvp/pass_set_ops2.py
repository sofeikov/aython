# mvp: pass
s = {1, 2} | {2, 3}
print(s)
print(sorted(s))
t = {1, 2} & {2, 3}
print(t)
u = {1, 2} ^ {2, 3}
print(sorted(u))
print({1, 2} - {2, 3})
a = {10, 3, 7, 1, 9, 2, 8, 4, 6, 5, 0, 11}
b = {5, 6, 7, 20, 30}
print(a | b)
print(a & b)
print(a ^ b)
print(a.union(b))
print(a.intersection(b))
print(a.difference(b))
print(a.symmetric_difference(b))
m = {1, 1.5, None, True, (1, 2), 0}
n = {0, 2.5, None, False, (1, 2), 3}
print(m | n)
print(m & n)
print(m ^ n)
print(m.union([0, 9]))
print(sorted({1, 2}.union([2, 3, 4])))
v = {1, 2, 3}
v.update([3, 4])
print(sorted(v))
w = {1, 2}
w.update({2, 3})
print(sorted(w))
print({1, 2}.intersection([1, 3]))
print({1, 2, 3}.difference((2,)))
print(sorted({1, 2}.symmetric_difference([2, 3])))
print({1}.issubset([1, 2]))
print({1, 2}.issuperset({1}))
print({1, 2} < {1, 2, 3})
print({3, 1}.union({1}))
s2 = {3, 1, 2}
print(s2 | s2)
print(s2 & s2)
print(s2 ^ s2)
print(s2.union(s2))
print(s2 == (s2 | s2))
print((s2 ^ s2) == ({0} - {0}))
print(len({1, 2} & {3, 4}))
print(len({1} ^ {1}))
print(len({1, 2} - {1, 2}))
c = {1, 2, 3, 4, 5}
c.remove(3)
c.remove(1)
d = {3, 4, 5, 6}
print(c | d)
print(c & d)
print(c ^ d)
print(c.union(d))
print(c.intersection(d))
print(c.difference(d))
print(c.symmetric_difference(d))
