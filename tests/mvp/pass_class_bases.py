# mvp: pass
from inc_class_bases_helper import Base
import inc_class_bases_helper


class Animal:
    def __init__(self, legs=4):
        self.legs = legs
    def describe(self):
        return self.legs
    def grow(self, k=1):
        self.legs = self.legs + k
        return self.legs


class Dog(Animal):
    def bark(self):
        return self.describe() + 1
    def run(self, k=2):
        return self.grow(k) * 10


class Puppy(Dog):
    def squeak(self):
        return self.bark() + self.run()


class Rock(object):
    def weight(self):
        return 7


class Sub(Base):
    def double(self):
        return self.read() + self.read()


a = Animal(2)
print(a.describe())
print(a.grow(3))
d = Dog(1)
print(d.describe())
print(d.bark())
print(d.run())
print(d.run(3))
p = Puppy(0)
print(p.squeak())
print(p.describe())
r = Rock()
print(r.weight())
s = Sub(5)
print(s.read())
print(s.double())
print(s.bump(2))
t = inc_class_bases_helper.Base(9)
print(t.read())
print(t.bump())
u = inc_class_bases_helper.Base()
print(u.read())
w = inc_class_bases_helper.Sub2(4)
print(w.triple())
print(w.read())
v = inc_class_bases_helper.Sub2()
print(v.read())
if __name__ == "__main__":
    print("bases main")
else:
    print("bases imported")
