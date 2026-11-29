# mvp: skip
class Base:
    def __init__(self, v=1):
        self.v = v
    def read(self):
        return self.v
    def bump(self, k=1):
        self.v = self.v + k
        return self.v


class Sub2(Base):
    def triple(self):
        return self.read() * 3


if __name__ == "__main__":
    print("helper main")
