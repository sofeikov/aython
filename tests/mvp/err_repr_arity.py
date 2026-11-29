# mvp: error:TypeError
try:
    print(repr())
except TypeError:
    print("caught0")
try:
    print(repr(1, 2))
except TypeError:
    print("caught2")
print(repr("unreachable", "args"))
