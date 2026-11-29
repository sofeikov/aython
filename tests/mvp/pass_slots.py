# mvp: pass
from inc_slots_helper import HSlots
import inc_slots_helper


class Bare:
    __slots__ = ()
    "empty slots."
    def ping(self):
        "docstring only."


class Point:
    __slots__ = ("x", "y")
    def __init__(self, x=0, y=0):
        self.x = x
        self.y = y
    def getx(self):
        return self.x
    def gety(self):
        return self.y


class Child(Point):
    def total(self):
        return self.x + self.y
    def stash(self, v=0):
        self.z = v
        return self.z


class Decl:
    __slots__: tuple
    def ident(self):
        return 42


class Ann:
    __slots__: tuple = ("p",)
    def __init__(self):
        self.p = 5
    def getp(self):
        return self.p


b = Bare()
print(b.ping())
p = Point(3, 4)
print(p.x)
print(p.y)
print(p.getx())
print(p.gety())
c = Child(1, 2)
print(c.total())
print(c.stash(9))
print(c.z)
d = Decl()
print(d.ident())
a = Ann()
print(a.p)
print(a.getp())
h = HSlots(8)
print(h.geta())
print(h.getb())
print(h.a)
print(h.b)
h2 = inc_slots_helper.HSlots()
print(h2.geta())
print(h2.getb())
