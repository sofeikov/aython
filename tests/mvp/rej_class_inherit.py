# mvp: reject:unassigned name 'Later'
class D(Later):
    def m(self):
        return 1
class Later:
    def m(self):
        return 2
print("made it")
