# mvp: reject:unassigned name 'Base'
class A:
    def m(self):
        return 1
class D(A, Base):
    def o(self):
        return 2
print("made it")
