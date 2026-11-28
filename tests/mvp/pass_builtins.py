# mvp: pass
print(min([3, 1, 2]))
print(max([3, 1, 2]))
print(min("cba"))
print(max("cba"))
print(min((5, 2, 8)))
print(max(range(3, 9)))
print(sum([1, 2, 3]))
print(sum([1, 2], 10))
print(sum([]))
print(abs(-5))
print(abs(5))
print(abs(0))
print(abs(True))
for i, v in enumerate(["a", "b"]):
    print(i, v)
for i, v in enumerate(["x", "y"], 5):
    print(i, v)
for a, b in zip([1, 2], [3, 4]):
    print(a, b)
for a, b in zip([1, 2, 3], [10]):
    print(a, b)
for x in reversed([1, 2, 3]):
    print(x)
for x in reversed("abc"):
    print(x)
