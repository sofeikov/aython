# mvp: pass
e = set()
print(e)
print(len(e))
print(e == ({0} - {0}))
a = set([3, 1, 2, 2])
print(a)
print(sorted(a))
print(set((2, 1)))
print(sorted(set(range(4))))
print(sorted(set({2: 9, 1: 8})))
b = {5, 6}
print(sorted(set(b)))
print(sorted(set(b | {7})))
