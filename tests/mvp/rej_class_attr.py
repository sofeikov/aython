# mvp: reject:class C used as a value
class C:
    x = 1
    def m(self):
        return 1
print(C.x)
