# mvp: pass
print(isinstance(True, int))
print(isinstance(1, bool))
print(isinstance(1, int))
print(isinstance(True, bool))
print(isinstance(False, int))
print(isinstance(0, bool))
print(isinstance(None, int))
print(isinstance(None, bool))
print(isinstance(None, float))
print(isinstance(None, str))
print(isinstance(None, list))
print(isinstance(None, tuple))
print(isinstance(None, set))
print(isinstance(1, float))
print(isinstance(1.5, int))
print(isinstance(1.5, float))
print(isinstance(True, float))
print(isinstance("a", str))
print(isinstance("", str))
print(isinstance("a", int))
print(isinstance([1], list))
print(isinstance([], list))
print(isinstance([1], tuple))
print(isinstance((1,), tuple))
print(isinstance((), tuple))
print(isinstance((1,), list))
print(isinstance({1, 2}, set))
print(isinstance(set(), set))
print(isinstance({1, 2}, list))
print(isinstance(range(3), int))
print(isinstance(range(3), list))
print(isinstance(256, int))
print(isinstance(-5, int))
print(isinstance(1, (int, str)))
print(isinstance("a", (int, str)))
print(isinstance("a", (int, list)))
print(isinstance(1.5, (int, float)))
print(isinstance(1, ()))
print(isinstance("x", ()))
print(isinstance(None, (int, str)))
print(isinstance(True, (bool,)))
print(isinstance(True, (int,)))
print(isinstance(1, (bool,)))
print(isinstance(0, (int, int)))
print(isinstance([], (tuple, list)))
print(isinstance((1,), (tuple, list)))
print(isinstance({1, 2}, (set, list)))
print(isinstance("s", (bool, str, list)))
print(isinstance(3, (float, str, int)))


class C:
    def __init__(self):
        self.n = 1


c = C()
print(isinstance(c, int))
print(isinstance(c, bool))
print(isinstance(c, float))
print(isinstance(c, str))
print(isinstance(c, list))
print(isinstance(c, tuple))
print(isinstance(c, set))
print(isinstance(c, ()))
print(isinstance(c, (int, str)))
print(isinstance([c], list))


def check(v):
    if isinstance(v, int):
        return "int"
    if isinstance(v, str):
        return "str"
    return "other"


print(check(1))
print(check(True))
print(check("a"))
print(check([1]))
print(check(1.5))
