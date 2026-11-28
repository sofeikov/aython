# mvp: pass
from . import inc_rel_helper
from . import inc_rel_helper as rh
from .inc_rel_helper import VALUE
from .inc_rel_helper import double as d
from .inc_rel_helper import greet
from .inc_rel_helper import MODNAME as modname
from .inc_rel_helper import call_twice

print(VALUE)
VALUE = 99
print(VALUE)
print(inc_rel_helper.VALUE)
print(rh.VALUE)
print(inc_rel_helper.double(10))
print(d(21))
print(greet("bob"))
print(call_twice(21))
print(inc_rel_helper.call_twice(3))
if modname == "__main__":
    print("rel modname main")
else:
    print("rel modname imported")
if __name__ == "__main__":
    print("entry main")
else:
    print("entry imported")
