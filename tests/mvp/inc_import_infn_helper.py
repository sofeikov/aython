# mvp: skip
VALUE = 7


def double(n):
    return n + n


def with_default(a, b=10):
    return a + b


class Counter:
    def __init__(self, start=5):
        self.n = start
    def read(self):
        return self.n
