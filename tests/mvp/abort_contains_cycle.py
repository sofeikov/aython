# mvp: abort:RecursionError
a = []
b = []
a.append(b)
b.append(a)
c = [b]
print(a in c)
