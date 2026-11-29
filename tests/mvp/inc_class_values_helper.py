# mvp: skip
class HBase:
    HK1 = 42
    HK2: int = 7
    HK3 = (1, "x")
    def __init__(self, v=3):
        self.n = v
    def hread(self):
        return self.n
    def hget(self):
        return self.HK1
