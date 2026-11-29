# mvp: error:TypeError
try:
    print(chr("a"))
except TypeError:
    print("caught1")
print(chr(None))
