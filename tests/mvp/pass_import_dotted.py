# mvp: pass
import inc_dotpkg.alpha
import inc_dotpkg.alpha as al
import inc_dotpkg.beta
from inc_dotpkg.alpha import VALUE
from inc_dotpkg.alpha import double as d
from inc_dotpkg.alpha import greet
from inc_dotpkg.alpha import Counter
from inc_dotpkg import alpha as alpha2
from inc_dotpkg.beta import triple, TAG

print(VALUE)
VALUE = 99
print(VALUE)
print(inc_dotpkg.alpha.VALUE)
print(al.VALUE)
print(alpha2.VALUE)
print(d(21))
print(inc_dotpkg.alpha.double(4))
print(greet("bob"))
print(triple(10))
print(TAG)
print(inc_dotpkg.beta.TAG)
print(inc_dotpkg.beta.BVAL)
c = Counter()
print(c.bump(3))
e = inc_dotpkg.alpha.Counter()
print(e.bump(4))
print(inc_dotpkg.alpha.MODNAME)
print(inc_dotpkg.beta.BN)
if __name__ == "__main__":
    print("entry main")
else:
    print("entry imported")
