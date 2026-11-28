# mvp: pass
try:
    raise KeyError("m")
except (ValueError, KeyError):
    print("second")
try:
    raise ValueError("v")
except (ValueError, KeyError):
    print("first")
try:
    raise TypeError("t")
except (ValueError, KeyError):
    print("bad")
except TypeError:
    print("outer")
try:
    try:
        raise ValueError("x")
    except ():
        print("bad")
except ValueError:
    print("empty-fallthrough")
try:
    raise RecursionError("r")
except (RuntimeError,):
    print("sub-in-tuple")
try:
    raise ValueError("v")
except (ValueError, ValueError):
    print("dup")
try:
    raise KeyError("k")
except (ValueError, KeyError,):
    print("trailing")
try:
    raise IndexError("i")
except (ValueError, KeyError):
    print("bad")
except:
    print("bare")
try:
    raise IndexError("j")
except (ValueError, Exception):
    print("exc-in-tuple")
print("done")
