# mvp: pass
try:
    print("body")
finally:
    print("fin-normal")
try:
    try:
        print(1 // 0)
    finally:
        print("fin-abort")
except ZeroDivisionError:
    print("caught-outer")
def f(x):
    try:
        return 10 // x
    finally:
        print("cleanup")
print(f(2))
try:
    print(f(0))
except ZeroDivisionError:
    print("caught-f")
try:
    try:
        print("inner")
    finally:
        print("inner-fin")
finally:
    print("outer-fin")
try:
    raise ValueError
except ValueError:
    print("handled")
finally:
    print("fin-after-handler")
print("done")
