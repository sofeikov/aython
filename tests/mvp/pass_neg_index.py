# mvp: pass
a = [1, 2, 3]
print(a[-1])
print(a[-3])
print(a[-2])
s = "hello"
print(s[-1])
print(s[-5])
r = range(5)
print(r[-1])
print(r[-5])
a[-1] = 9
print(a)
print(a[-3])
try:
    print(a[-4])
except IndexError:
    print("caught")
try:
    print(s[-6])
except IndexError:
    print("caught")
try:
    print(r[-6])
except IndexError:
    print("caught")
