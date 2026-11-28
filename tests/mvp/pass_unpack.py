# mvp: pass
a = 1
b = 2
a, b = b, a
print(a)
print(b)
def f():
    return (7, 8)
x, y = f()
print(x)
print(y)
c, d = range(2)
print(c)
print(d)
e, g = "hi"
print(e)
print(g)
h, i = {"x": 1, "y": 2}
print(h)
print(i)
for k, v in [(1, 2), (3, 4)]:
    print(k)
    print(v)
p, q = [10, 20]
print(p)
print(q)
