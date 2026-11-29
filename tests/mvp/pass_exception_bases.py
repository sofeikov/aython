# mvp: pass
from inc_exception_bases_helper import H
import inc_exception_bases_helper


class E(Exception):
    def describe(self):
        return 1
    def grow(self, k=2):
        return self.describe() + k


class V(ValueError):
    def __init__(self, v=3):
        self.v = v
    def load(self):
        return self.v


class W(V):
    def double(self):
        return self.load() + self.load()


class S(H):
    def triple(self):
        return self.read() * 3


class B(BaseException):
    def code(self):
        return 7


e = E()
print(e.describe())
print(e.grow())
print(e.grow(5))
v = V()
print(v.load())
w = W(4)
print(w.load())
print(w.double())
u = W()
print(u.load())
h = H(9)
print(h.read())
print(h.bump())
s = S(2)
print(s.read())
print(s.triple())
t = inc_exception_bases_helper.H(5)
print(t.read())
b = B()
print(b.code())
try:
    raise ValueError
except ValueError:
    print("caught")
if __name__ == "__main__":
    print("bases main")
else:
    print("bases imported")
