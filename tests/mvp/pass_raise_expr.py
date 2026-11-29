# mvp: pass
x = 1
try:
    raise x
except TypeError:
    print("caught-int")
s = "boom"
try:
    raise s
except TypeError:
    print("caught-str")
a = [1, 2]
try:
    raise a
except TypeError:
    print("caught-list")
def boom(n):
    return n
try:
    raise boom(1 // 0)
except ZeroDivisionError:
    print("caught-order")
class C:
    def __init__(self):
        self.x = 1
try:
    raise C()
except TypeError:
    print("caught-construct")
def f():
    return 42
try:
    raise f()
except TypeError:
    print("caught-call")
def raiser(exception):
    raise exception
try:
    raiser(7)
except TypeError:
    print("caught-param")
print("done")
