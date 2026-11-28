# mvp: pass
s = "hello"
print(s[::-1])
print(s[::2])
print(s[1:4:2])
a = [1, 2, 3, 4, 5]
print(a[::-1])
print(a[::2])
print(a[5::-2])
print(a[10:-100:2])
print(a[2:0:1])
print(a[0:5:-1])
print(s[10:-100:2])
print(s[10:0:-1])
r = range(10)
print(r[::-1])
print(r[::2])
print(r[5::-1])
print(r[:5:-1])
print(r[8:2:-2])
print(r[2:8:2])
try:
    print(a[::0])
except ValueError:
    print("caught")
