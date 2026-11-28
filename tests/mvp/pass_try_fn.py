# mvp: pass
def f(x):
    try:
        return 10 // x
    except ZeroDivisionError:
        return -1
print(f(2))
print(f(0))
def g(x):
    return 10 // x
try:
    print(g(0))
except ZeroDivisionError:
    print(99)
print(g(2))
