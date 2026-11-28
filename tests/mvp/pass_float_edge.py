# mvp: pass
print(-7.0 // 2)
print(7.0 // -2)
print(-7.0 // 2.0)
print(7.5 // 2)
print(7 // 2.0)
print(-7.5 % 2)
print(7.5 % -2)
print(-7.5 % -2)
print(9007199254740993 == 9007199254740992.0)
print(9007199254740993 > 9007199254740992.0)
print(9007199254740993 < 9007199254740992.0)
print(1.5 in [1.5, 2.0])
print(2 in [1.5, 2.0])
print(2 not in [1.5])
print({1.0: "a", 1: "b"})
print({1: "a"}[1.0])
print(1 in {1.0: "x"})
print(1.0 in {1: "x"})
print(not 0.0)
print(not -0.0)
print(True and 1.5)
print(0.0 or "dflt")
print(1e400)
print(-1e400)
print(1e400 - 1e400)
x = 1e400 - 1e400
print(x == x)
print(x != x)
print(not x)
print(5.0 // 1e400)
print(-5.0 // 1e400)
print(1.0 % 1e400)
try:
    print(1.5 // 0.0)
except ZeroDivisionError:
    print("caught floordiv")
try:
    print(1.5 % 0.0)
except ZeroDivisionError:
    print("caught mod")
try:
    print(1.5 < "a")
except TypeError:
    print("caught cmp")
try:
    print(len(1.5))
except TypeError:
    print("caught len")
