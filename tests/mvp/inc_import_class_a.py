# mvp: skip
class Counter:
    def __init__(self, start=0):
        self.n = start
    def bump(self, step=1):
        self.n = self.n + step
        return self.read()
    def read(self):
        return self.n


class Box:
    def __init__(self, v=10):
        self.v = v
    def fetch(self):
        return self.v
    def bumped(self, k=2):
        return self.fetch() + k
