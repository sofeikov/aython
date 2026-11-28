a = [10, 20, 30, 40, 50]
total = 0
i = 0
while i < 4000000:
    total = total + a[i % 5]
    i = i + 1
print(total)
