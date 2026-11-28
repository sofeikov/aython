# mvp: pass
print(2 ** 10)
print(2 ** -1)
print((-2) ** 2)
print(-2 ** 2)
print(2 ** 3 ** 2)
print(0 ** 0)
print(10.0 ** 2)
print(4 ** 0.5)
print(2 * 3 ** 2)
print((2 * 3) ** 2)
print(2 ** 62)
print(0 ** 5)
print(5 ** 0)
print(True ** 2)
print(2 ** False)
print((-2) ** -1)
print((-2.5) ** 2)
x = 3
x **= 2
print(x)
y = 2.0
y **= 3
print(y)
z = 2
z **= -1
print(z)
m = 0 - 9223372036854775807 - 1
print(m ** 1)
print(m ** 0)
print(not 2 ** 2)
print(2 ** 2 == 4)
try:
    print(0 ** -1)
except ZeroDivisionError:
    print("caught-zero")
try:
    print(0.0 ** -2.0)
except ZeroDivisionError:
    print("caught-float-zero")
