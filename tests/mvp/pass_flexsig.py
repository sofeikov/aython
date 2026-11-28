# mvp: pass
def add(a, b=2, c="x"):
    return a + b
print(add(1))
print(add(1, 3))
print(add(a=5))
print(add(1, b=10))
def acc(xs=[]):
    xs.append(1)
    return xs
print(acc())
print(acc())
print(acc())
def f(a, *args):
    print(a)
    print(args)
f(1)
f(1, 2, 3)
def g(a, *, b, c=3):
    return a + b + c
print(g(1, b=2))
print(g(1, b=2, c=10))
def h(a, **kw):
    print(a)
    print(kw)
h(1)
h(1, x=2, y=3)
def i(*args, **kw):
    print(args)
    print(kw)
i(1, 2, x=3)
def fwd(*args, **kw):
    return g(*args, **kw)
print(fwd(1, b=2))
xs = [10, 20]
print(g(xs[0], b=xs[1]))
d = {"b": 5}
print(g(1, **d))
print(g(*[1], **{"b": 2, "c": 4}))
def k(a, *args, c, **kw):
    print(a)
    print(args)
    print(c)
    print(kw)
k(1, 2, 3, c=4, x=5)
print(add(*[1, 2]))
print(add(*[1], **{"b": 5}))
try:
    print(add())
except TypeError:
    print("missing")
try:
    print(add(1, a=2))
except TypeError:
    print("dup")
try:
    print(add(1, z=9))
except TypeError:
    print("unknown")
try:
    print(g(1))
except TypeError:
    print("kwonly-missing")
