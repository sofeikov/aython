# mvp: pass
try:
    raise ValueError
except ValueError:
    print("h1")
    try:
        raise
    except ValueError:
        print("h2")
try:
    try:
        raise KeyError
    except KeyError:
        print("outer")
        try:
            raise ValueError
        except ValueError:
            print("inner")
        raise
except KeyError:
    print("reraised-outer")
print("done")
