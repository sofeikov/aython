x = 0
i = 0
while i < 6000000:
    x = (x + 1) % 256
    i = i + 1
print(x)
