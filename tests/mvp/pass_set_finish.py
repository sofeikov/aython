# mvp: pass
e = set()
print(e)
print(len(e))
print(e == ({0} - {0}))
print(sorted(set([3, 1, 2, 2])))
print(sorted(set((2, 1))))
print(sorted(set(range(4))))
print(sorted(set({2: 9, 1: 8})))
b = {5, 6}
print(sorted(set(b)))
c = {1, 2, 3}
c.clear()
print(c)
print(len(c))
c.add(9)
print(c)
o = {3, 1, 2}
q = o.copy()
print(q)
print(o == q)
print(q is o)
q.add(7)
print(o)
print(q)
print({1, 2}.isdisjoint({3, 4}))
print({1, 2}.isdisjoint([2, 5]))
print(set().isdisjoint(set()))
print({1}.isdisjoint({1}))
print({1, 2}.isdisjoint((3,)))
print({1, 2}.isdisjoint(range(5)))
d = {10, 3, 7, 1, 9, 2, 8, 4, 6, 5, 0, 11}
print(d)
d.difference_update({5, 6, 7})
print(d)
d2 = {1, 2, 3}
d2.difference_update([2])
print(sorted(d2))
s = {1, 2}
s.difference_update(s)
print(s)
r = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9}
r.remove(0)
print(r)
r.difference_update({1})
print(r)
i = {1, 2, 3, 4, 5, 6, 7, 8, 9}
i.intersection_update({7, 8, 9, 100})
print(i)
j = {10, 3, 7, 1, 9, 2, 8, 4, 6, 5, 0, 11}
j.intersection_update({5, 6, 7, 20, 30})
print(j)
k = {1, 2}
k.intersection_update(k)
print(sorted(k))
m = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9}
m.remove(0)
m.intersection_update({9, 8, 7, 100})
print(m)
y = {1, 2, 3}
y.symmetric_difference_update([2, 4])
print(sorted(y))
z = {10, 3, 7, 1, 9, 2, 8, 4, 6, 5, 0, 11}
z.symmetric_difference_update({5, 6, 7, 20, 30})
print(z)
w = {1, 2}
w.symmetric_difference_update(w)
print(w)
v = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
v.remove(1)
v.remove(5)
v.symmetric_difference_update({5, 20, 21})
print(v)
try:
    set([1, [2]])
    print("no-error")
except TypeError:
    print("caught-unhashable-ctor")
try:
    s = {1}
    s.add([2])
    print("no-error")
except TypeError:
    print("caught-unhashable-add")
try:
    {1}.difference_update([[1]])
    print("no-error")
except TypeError:
    print("caught-unhashable-diffupdate")
try:
    {1, 2}.symmetric_difference_update([[1]])
    print("no-error")
except TypeError:
    print("caught-unhashable-symdiffupdate")
try:
    print({1}.isdisjoint([[1]]))
    print("no-error")
except TypeError:
    print("caught-unhashable-isdisjoint")
try:
    {1}.intersection_update(5)
    print("no-error")
except TypeError:
    print("caught-noniter-isectupdate")
try:
    print({1}.isdisjoint(5))
    print("no-error")
except TypeError:
    print("caught-noniter-isdisjoint")
try:
    print(set(5))
    print("no-error")
except TypeError:
    print("caught-noniter-ctor")
try:
    (1).clear()
    print("no-error")
except Exception:
    print("caught-wrong-recv")
try:
    {1}.clear()
    print("clear-ok")
except Exception:
    print("no-error")
