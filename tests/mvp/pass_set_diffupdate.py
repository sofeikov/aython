# mvp: pass
s = {1, 2, 3}
s.difference_update([2])
print(sorted(s))
s.difference_update({1, 9})
print(sorted(s))
t = {1, 2}
t.difference_update(t)
print(t)
u = {10, 3, 7, 1, 9, 2, 8, 4, 6, 5, 0, 11}
print(u)
u.difference_update({5, 6, 7})
print(u)
