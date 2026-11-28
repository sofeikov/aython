# mvp: pass
try:
    raise RecursionError
except RuntimeError:
    print("caught-sub")
try:
    raise RuntimeError
except RecursionError:
    print("wrong")
except RuntimeError:
    print("caught-parent")
try:
    raise RecursionError
except RecursionError:
    print("caught-exact")
print("done")
