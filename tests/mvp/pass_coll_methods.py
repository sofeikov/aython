# mvp: pass
a = [1, 2, 3]
a.extend([4, 5])
print(a)
a.extend("hi")
print(a)
print(a.pop())
print(a)
print(a.pop(0))
print(a)
a.remove("h")
print(a)
c = []
c.extend(range(3))
print(c)
g = [0]
g.extend({"k": 1, "m": 2})
print(g)
d = {"a": 1, "b": 2}
print(d.get("a"))
print(d.get("z"))
print(d.get("z", 9))
print(d.pop("a"))
print(d)
print(d.pop("z", 7))
print(d)
d.setdefault("c", 3)
print(d)
print(d.setdefault("b"))
print(d.setdefault("e"))
print(d)
d.update({"f": 6, "b": 20})
print(d)
print(len(d.keys()))
for k in d.keys():
    print(k)
for v in d.values():
    print(v)
for kv in d.items():
    print(kv[0], kv[1])
del d["f"]
print(d)
b = [10, 20, 30]
del b[1]
print(b)
