# mvp: reject:isinstance class
class C:
    def __init__(self):
        self.n = 1
print(isinstance(1, C))
