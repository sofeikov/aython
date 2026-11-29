# mvp: reject:takes no arguments
class E(Exception):
    def m(self):
        return 1


e = E(1)
print(e.m())
