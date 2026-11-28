# mvp: pass
a = [1]
b = [1]
i = 0
while i < 50:
    a = [a]
    b = [b]
    i = i + 1
c = [b]
print(a in c)
print(a not in c)
d = [2]
i = 0
while i < 50:
    d = [d]
    i = i + 1
print(d in c)
print(d not in c)
