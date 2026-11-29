# mvp: pass
# Chained comparisons: every operator kind, mixed legs, any length.
# Each middle operand evaluates exactly once, left to right, with lazy
# AND between the legs; the verdict is always a real bool.
print(1 < 2 < 3)
print(1 < 2 <= 2)
print(1 < 2 == 2)
print(3 != 2 < 3)
print(1 < 2 > 0)
print(1 <= 1 >= 1)
print(3 < 2 < 1)
print(5 < 3 < 10)
print(1 < 2 < 3 < 4)
print(1 < 2 < 3 < 3)
print(1.5 < 2.5 <= 3.0)
print("a" < "b" == True)
print({1} < {1, 2} < {1, 2, 3})
print({1, 2} > {1} == True)
x = 5
print(0 <= x <= 10)
print(0 <= x + 100 <= 10)
a = [1, 2]
print(a is a == True)
print(a is a != False)
print(a is [1, 2] == False)
print(None is None != True)
print(() is () == True)
print(1 in [1, 2] == True)
print(4 in [1, 2] == False)
print("b" in "abc" != False)
print("z" not in "abc" == True)
print(2 in range(5) == True)
print(1 in () == False)
print(1 in [] == False)
print("k" in {"k": 1} != False)
print(not 1 < 2 < 3)
print(not 3 < 2 < 1)
print((1 < 2 < 3) and (2 < 3 < 4))
print((a == a) and (1 in a) and (a is a))
print((1 < 2) == True)
print((1 < 2) < 3)
if 1 < 2 < 3:
    print("chain-if")
y = 0
while y < 3 < 10:
    print(y)
    y = y + 1


def _ctoi(c):
    return ord(c)


c = "A"
print(0 <= _ctoi(c) <= 127)
print(65 <= _ctoi(c) <= 90)
print(48 <= _ctoi(c) <= 57)


def m(v, seen):
    seen.append(v)
    return v


seen = []
print(m(1, seen) < m(2, seen) < m(3, seen))
print(seen)
print(m(5, seen) < m(1, seen) < m(9, seen))
print(seen)
