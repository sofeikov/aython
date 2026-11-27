# mvp: pass
def fact(n):
    total = 1
    i = 1
    while i <= n:
        total = total * i
        i = i + 1
    return total
print(fact(5))
print(fact(0))
