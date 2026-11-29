# mvp: reject:overrides not supported
class A:
    def fetch(self):
        return 1
class D(A):
    def fetch(self):
        return 2
print("made it")
