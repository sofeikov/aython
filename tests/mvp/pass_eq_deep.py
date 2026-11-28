# mvp: pass
a = [1]
b = [1]
i = 0
while i < 50:
    a = [a]
    b = [b]
    i = i + 1
print(a == b)
print(a != b)
d = [2]
i = 0
while i < 50:
    d = [d]
    i = i + 1
print(a == d)
print(a != d)
