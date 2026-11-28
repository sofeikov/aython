d = {}
i = 0
while i < 2000:
    d[i] = i * i
    i = i + 1
total = 0
i = 0
while i < 2000:
    total = total + d[i]
    i = i + 1
print(len(d))
print(total)
