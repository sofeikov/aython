# mvp: pass
try:
    try:
        raise RuntimeError
    except ValueError:
        print(100)
except RuntimeError:
    print(200)
for i in range(3):
    try:
        print(10 // i)
    except ZeroDivisionError:
        print(-1)
