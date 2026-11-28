# mvp: pass
from inc_import_class_a import Counter
import inc_import_class_a
import inc_import_class_b

c = Counter(5)
print(c.read())
print(c.bump(3))
print(c.bump())
print(c.bump(step=2))
d = inc_import_class_a.Counter(10)
print(d.read())
print(c is d)
print(c is c)
b = inc_import_class_a.Box()
print(b.fetch())
print(b.bumped())
print(b.bumped(5))
e = Counter()
print(e.read())
f = inc_import_class_b.make(7)
print(f.read())
print(inc_import_class_b.make_boxed(8))
print(inc_import_class_b.make_bumped(8))
