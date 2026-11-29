# mvp: error:TypeError
try:
    print(ord("ab"))
except TypeError:
    print("caught1")
try:
    print(ord(""))
except TypeError:
    print("caught2")
print(ord(1))
