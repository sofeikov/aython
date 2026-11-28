# mvp: pass
s = {3, 1, 2}
print(s)
print(len(s))
print(2 in s)
print(9 in s)
print(s == {1, 2, 3})
print(s != {1})
s.add(5)
print(s)
s.remove(1)
print(s)
s.discard(9)
print(len(s))
e = {7}
e.remove(7)
print(e)
print(len(e))
for x in s:
    print(x)
t = {1, 2} - {2, 3}
print(t)
print({1, 2} < {1, 2, 3})
print({1, 2} <= {1, 2})
print({3, 1} == {1, 3})
