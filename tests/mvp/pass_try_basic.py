# mvp: pass
try:
    x = 1 // 0
    print(100)
except ZeroDivisionError:
    print(7)
print(8)
try:
    print(5)
except ValueError:
    print(6)
try:
    raise KeyError("m")
except ValueError:
    print(2)
except KeyError:
    print(3)
try:
    raise TypeError("t")
except Exception:
    print(9)
try:
    raise OverflowError
except:
    print(11)
