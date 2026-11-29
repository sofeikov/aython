# mvp: pass
a = [1, 2, 3]
a[0:1] = [9]
print(a)
a[1:3] = [8, 7]
print(a)
a[:] = [1, 2, 3]
print(a)
a[1:2] = []
print(a)
a[0:0] = [0]
print(a)
a[3:3] = [4, 5]
print(a)
a[-2:] = [8, 9, 10]
print(a)
a[:-4] = [1]
print(a)
a[-100:100] = [7]
print(a)
a[10:20] = [4]
print(a)
a[2:0] = [9, 9]
print(a)
del a[0:1]
print(a)
del a[-1:]
print(a)
del a[:]
print(a)
print(len(a))
b = [1, 2, 3, 4]
b[:] = b
print(b)
b[1:3] = b
print(b)
b[0:0] = b
print(b)
c = [1, 2]
c[0:2] = "hi"
print(c)
d = [1, 2, 3]
d[1:2] = range(3)
print(d)
e = [5]
e[:] = (7, 8)
print(e)
f = [1, 2, 3]
f[0:3] = {"k": 1}
print(f)
g = [0]
g[:] = {3, 1, 2}
print(g)
h = [1, 2, 3, 4, 5, 6]
i = h[1:2]
print(i)
i[:] = range(100)
print(len(i))
print(i[0])
print(i[99])
j = [1, 2, 3]
j[True:2] = [False]
print(j)
k = [1, 2, 3]
k[0:3] = k[0:2] + [4]
print(k)
