# mvp: pass
class Counter:
    "a mutable counter."
    def __init__(self, start=0):
        self.n = start
    def bump(self, step: int = 1) -> int:
        self.n = self.n + step
        return self.n
    def read(self):
        return self.n

c = Counter()
print(c.read())
print(c.bump(5))
print(c.bump())
print(c.bump(step=2))
d = Counter(10)
print(d.read())
print(c.read())
print(c is d)
print(c is c)
