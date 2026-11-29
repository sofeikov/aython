# mvp: pass
x = y = 42
print(x)
print(y)
a = b = c = "hi"
print(a)
print(b)
print(c)
p = q = [1, 2]
print(p)
print(q)
q.append(3)
print(p)
print(q)
x = y = []
x.append(9)
print(y)
print(x is y)
m = 1
n = m = m + 4
print(m)
print(n)
s = t = 0
if s == 0:
    s = t = 99
print(s)
print(t)
def f():
    print("once")
    return 7
u = v = f()
print(u)
print(v)
big = b1 = b2 = 6 * 7
print(big)
print(b1)
print(b2)
x = x = 1
print(x)
x = 1
x = x = 2
print(x)
y = 5
x = y = x
print(x)
print(y)
z = z = [9]
print(z)
z.append(10)
print(z)
