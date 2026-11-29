# mvp: skip
VALUE = 41


def double(n):
    return n * 2


def greet(name):
    return "hi " + name


class Counter:

    def __init__(self):
        self.n = 0

    def bump(self, step):
        self.n = self.n + step
        return self.n


MODNAME = __name__
