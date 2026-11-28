d = {"a": 1, "b": 2, "c": 3, "d": 4, "e": 5}
total = 0
i = 0
while i < 4000000:
    total = total + d["c"]
    i = i + 1
print(total)
