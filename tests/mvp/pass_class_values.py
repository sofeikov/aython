# mvp: pass
from inc_class_values_helper import HBase
import inc_class_values_helper

class Base:
    I = 1
    F = 2.5
    S = "hi"
    B = True
    N = None
    T = (1, (2, "a"))
    K = 10
    A: int = 11
    Neg = -5
    NegF = -2.5
    E = ()
    def __init__(self, a=5):
        self.n = a
    def read(self):
        return self.n
    def getk(self):
        return self.K


class Sub(Base):
    K = 99
    U = (None, True, 3.25)
    V: str = "sub"
    def extra(self):
        return self.read() + 1


class Empty(Sub):
    pass


class W:
    v = 100
    def __init__(self):
        self.v = 200
    def getv(self):
        return self.v


b = Base()
print(b.I)
print(b.F)
print(b.S)
print(b.B)
print(b.N)
print(b.T)
print(b.K)
print(b.A)
print(b.Neg)
print(b.NegF)
print(b.E)
print(b.n)
print(b.getk())
s = Sub(6)
print(s.I)
print(s.K)
print(s.U)
print(s.V)
print(s.T)
print(s.n)
print(s.extra())
e = Empty(7)
print(e.I)
print(e.K)
print(e.U)
print(e.n)
w = W()
print(w.v)
print(w.getv())
h = HBase()
print(h.HK1)
print(h.HK2)
print(h.HK3)
print(h.hget())
print(h.n)
h2 = inc_class_values_helper.HBase()
print(h2.HK1)
print(h2.HK2)
