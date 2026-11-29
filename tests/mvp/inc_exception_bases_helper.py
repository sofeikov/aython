# mvp: skip
class H(ValueError):
    def __init__(self, v=1):
        self.v = v
    def read(self):
        return self.v
    def bump(self, k=1):
        self.v = self.v + k
        return self.v


if __name__ == "__main__":
    print("helper main")
else:
    print("helper imported")
