# mvp: skip
class HSlots:
    __slots__ = ("a", "b")
    def __init__(self, a=1):
        self.a = a
        self.b = 2
    def geta(self):
        return self.a
    def getb(self):
        return self.b
