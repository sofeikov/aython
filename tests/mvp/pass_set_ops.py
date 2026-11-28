# mvp: pass
s = {10, 3, 7, 1, 9, 2, 8, 4, 6, 5, 0, 11}
print(s)
print(len(s))
t = {-1, -5, 100, -100}
print(t)
u = {None, 1, 2}
print(len(u))
print(None in u)
print(2 in u)
print(u == {2, 1, None})
f = {1.5, 0.5, 2.5, 1, 0}
print(f)
g = {(1, 2), (3,), ()}
print(g)
print(sorted(s))
print(min(s))
print(max(s))
print(sum(s))
a = {1, 2, 3}
print(a.pop())
print(a)
b = {True, False, 2}
print(b)
print(len(b))
print(True in b)
w = {"a", "b"}
print(len(w))
print("a" in w)
print(w == {"a", "b"})
print(w != {"a"})
w.add("c")
print(len(w))
w.discard("zzz")
print(len(w))
print({1, 2} > {1})
print({1, 2} >= {2, 3})
print({2} - {1, 2, 3})
k = [0]
k.extend({3, 1})
print(k)
x, y = {4, 5}
print(x)
print(y)
