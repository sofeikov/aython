def ident(x):
    return x
i = 0
y = 0
while i < 5000000:
    y = ident(i)
    i = i + 1
print(y)
