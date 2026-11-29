# mvp: pass
x = 7
x /= 2
print(x)
y = 7.5
y /= 2
print(y)
z = 5
z /= 2.0
print(z)
a = 7
a //= 2
print(a)
b = 7.5
b //= 2
print(b)
c = 7
c //= 2.0
print(c)
d = -7
d //= 2
print(d)
e = 7
e %= 3
print(e)
f = -7
f %= 3
print(f)
g = 7.5
g %= 2.0
print(g)
h = 12
h &= 10
print(h)
i = 12
i |= 10
print(i)
j = 12
j ^= 10
print(j)
t = True
t &= True
print(t)
u = True
u |= False
print(u)
k = 1
k <<= 3
print(k)
m = 16
m >>= 2
print(m)
s1 = {1, 2}
s1 |= {2, 3}
print(s1)
s2 = {1, 2, 3}
s2 &= {2, 3, 4}
print(s2)
s3 = {1, 2, 3}
s3 ^= {2, 3, 4}
print(s3)
try:
    q = 1
    q /= 0
except ZeroDivisionError:
    print("caught-div")
try:
    r = 7.5
    r //= 0.0
except ZeroDivisionError:
    print("caught-floordiv")
try:
    w = 7
    w %= 0
except ZeroDivisionError:
    print("caught-mod")
try:
    v = 1
    v <<= -1
except ValueError:
    print("caught-shl")
try:
    n = 16
    n >>= -2
except ValueError:
    print("caught-shr")
