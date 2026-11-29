# mvp: pass
try:
    raise NotImplementedError
except NotImplementedError:
    print("caught-exact")
try:
    raise NotImplementedError("msg")
except NotImplementedError:
    print("caught-msg")
try:
    raise NotImplementedError
except:
    print("caught-bare")
try:
    raise NotImplementedError
except Exception:
    print("caught-exception")
try:
    raise NotImplementedError
except (ValueError, NotImplementedError):
    print("caught-tuple")
try:
    raise NotImplementedError
except (NotImplementedError, ValueError):
    print("caught-tuple-rev")
try:
    raise NotImplementedError
except RuntimeError:
    print("caught-parent")
try:
    raise NotImplementedError
except RecursionError:
    print("wrong-sibling")
except NotImplementedError:
    print("caught-second")
try:
    raise RuntimeError
except NotImplementedError:
    print("wrong-child")
except RuntimeError:
    print("caught-rt")
try:
    raise NotImplementedError
except (RuntimeError, ValueError):
    print("caught-parent-tuple")
try:
    raise NotImplementedError
except NotImplementedError:
    try:
        raise
    except NotImplementedError:
        print("caught-reraise")
print("done")
