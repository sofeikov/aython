# mvp: error:ValueError
try:
    print(chr(-1))
except ValueError:
    print("caught1")
print(chr(1114112))
