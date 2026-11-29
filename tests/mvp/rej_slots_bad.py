# mvp: reject:__slots__
class BadCall:
    __slots__ = (len("ab"),)
    def m(self):
        return 1


class BadName:
    __slots__ = OTHER
    def n(self):
        return 2


class BadList:
    __slots__ = ["a", "b"]
    def q(self):
        return 3
print(1)
