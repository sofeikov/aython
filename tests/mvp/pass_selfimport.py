# mvp: pass
import inc_selfimport_helper
from inc_selfimport_helper import VALUE

print(VALUE)
print(inc_selfimport_helper.VALUE)
print(inc_selfimport_helper.AFTER)
print(inc_selfimport_helper.double(4))
if __name__ == "__main__":
    print("entry main")
else:
    print("entry imported")
