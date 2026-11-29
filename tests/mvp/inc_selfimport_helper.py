# mvp: skip
VALUE = 41
EXTRA = 5


def double(n):
    return n + n


import inc_selfimport_helper
import inc_selfimport_helper as h

AFTER = 7

print(inc_selfimport_helper.VALUE)
print(h.VALUE)
print(inc_selfimport_helper.EXTRA)
print(h.EXTRA)
print(inc_selfimport_helper.AFTER)
print(h.AFTER)
print(inc_selfimport_helper.double(21))
print(h.double(21))
if __name__ == "__main__":
    print("helper main")
else:
    print("helper not main")
