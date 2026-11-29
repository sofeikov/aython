# mvp: skip
class Base1:
    K = 101
    B1 = 11
    def __init__(self, v=1):
        self.v = v
    def first(self):
        return self.v + 1000
    def uno(self):
        return self.first() + 1


class Base2:
    K = 202
    B2 = 22
    def __init__(self, v=2):
        self.v = v
    def second(self):
        return self.v + 2000
    def dos(self):
        return self.second() + 2


class Sub(Base1, Base2):
    K = 303
    OWN = 33
    def sub(self):
        return self.first() + self.second()


if __name__ == "__main__":
    print("helper main")
