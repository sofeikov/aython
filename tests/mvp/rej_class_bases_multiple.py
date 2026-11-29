# mvp: reject:keyword bases
class A:
    def m(self):
        return 1
class B:
    def n(self):
        return 2
class D(A, B, metaclass=object):
    def o(self):
        return 3
print("made it")
