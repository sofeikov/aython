# mvp: pass
import inc_import_from_helper
from inc_import_from_helper import x
from inc_import_from_helper import double as d
from inc_import_from_helper import double

print(x)
x = 2
print(x)
print(inc_import_from_helper.x)
print(d(21))
print(double(21))
print(inc_import_from_helper.double(4))
