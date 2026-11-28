# mvp: pass
print(True and False)
print(True or False)
print(0 or 5)
print(3 and 0)
print([] or "x")
print(1 and 2 and 0 and 3)
print(0 or 0 or 7)
print(True or (1 // 0))
print(False and (1 // 0))
print((1 < 2) and (3 > 4))
print(not (0 and 5))
print(([] and 99) or [1])
x = 5
if x > 1 and x < 10:
    print(1)
if x > 10 or x < 1:
    print(2)
else:
    print(3)
i = 0
while i < 5 and i >= 0:
    i = i + 1
print(i)
