def add4(a, b, c, d):
    return a + b + c + d
i = 0
y = 0
while i < 3000000:
    y = add4(i, i, i, i)
    i = i + 1
print(y)
