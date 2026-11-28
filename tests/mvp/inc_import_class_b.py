# mvp: skip
from inc_import_class_a import Counter
import inc_import_class_a


def make(n):
    c = Counter(n)
    return c


def make_boxed(n):
    b = inc_import_class_a.Box(n)
    return b.fetch()


def make_bumped(n):
    b = inc_import_class_a.Box(n)
    return b.bumped(3)
