# mvp: pass
import inc_multi_bases_helper


class Left:
    K = 1
    KEEP = 10
    TIE = "L"
    def __init__(self, v=4):
        self.v = v
    def left(self):
        return self.v + 100
    def shared(self):
        return 1000


class Right:
    K = 2
    HOLD = 20
    TIE = "R"
    def right(self):
        return self.v + 200
    def other(self):
        return 2000


class Both(Left, Right):
    K = 3
    OWN = 30
    def both(self):
        return self.left() + self.right()
    def mix(self):
        return self.shared() + self.other()


class Chain(Both):
    def chain(self):
        return self.both() + self.mix()


class Erased(Left, ValueError):
    EOWN = 44
    def erased(self):
        return self.left() + 1


class DiaA:
    DK = 1
    def __init__(self, v=10):
        self.v = v
    def dwho(self):
        return 1


class DiaB(DiaA):
    def dbee(self):
        return self.v + 1


class DiaC(DiaA):
    DK = 3
    def __init__(self, v=20):
        self.v = v
    def dcee(self):
        return self.v + 2


class DiaD(DiaB, DiaC):
    def ddee(self):
        return self.dbee() + self.dcee()


class Entry(inc_multi_bases_helper.Base1, inc_multi_bases_helper.Base2):
    def entry(self):
        return self.first() + self.second()


class Mixed(inc_multi_bases_helper.Sub):
    def mixed(self):
        return self.sub() + self.first()


b = Both()
print(b.left())
print(b.right())
print(b.shared())
print(b.other())
print(b.both())
print(b.mix())
print(b.v)
print(b.K)
print(b.TIE)
print(b.KEEP)
print(b.HOLD)
print(b.OWN)
y = Both(11)
print(y.v)
print(y.left())
c = Chain(7)
print(c.both())
print(c.mix())
print(c.chain())
print(c.v)
print(c.K)
e = Erased()
print(e.erased())
print(e.K)
print(e.EOWN)
e2 = Erased(8)
print(e2.erased())
d = DiaD()
print(d.DK)
print(d.v)
print(d.dwho())
print(d.dbee())
print(d.dcee())
print(d.ddee())
n = Entry(3)
print(n.entry())
print(n.first())
print(n.second())
print(n.v)
print(n.K)
s = inc_multi_bases_helper.Sub(9)
print(s.sub())
print(s.first())
print(s.K)
print(s.B1)
print(s.B2)
x = Mixed(6)
print(x.mixed())
print(x.sub())
print(x.K)
if __name__ == "__main__":
    print("multi main")
else:
    print("multi imported")
