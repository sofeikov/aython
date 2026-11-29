# mvp: pass
log = []
try:
    log.append("body")
except ValueError:
    log.append("handler")
else:
    log.append("else")
print(log)
log = []
try:
    log.append("body")
    raise ValueError
except ValueError:
    log.append("handler")
else:
    log.append("else")
print(log)
log = []
try:
    log.append("body")
except ValueError:
    log.append("handler")
else:
    log.append("else")
finally:
    log.append("finally")
print(log)
log = []
try:
    log.append("body")
    raise ValueError("x")
except ValueError:
    log.append("handler")
else:
    log.append("else")
finally:
    log.append("finally")
print(log)
def f(x):
    try:
        return 10 // x
    except ZeroDivisionError:
        return -1
    else:
        return -2
print(f(2))
print(f(0))
def g(x):
    try:
        return 10 // x
    except ZeroDivisionError:
        return -1
    else:
        return -2
    finally:
        print("cleanup")
print(g(2))
print(g(0))
try:
    try:
        raise RuntimeError
    except ValueError:
        print(100)
    else:
        print(200)
except RuntimeError:
    print(300)
log = []
try:
    log.append("outer-body")
except ValueError:
    log.append("outer-handler")
else:
    try:
        log.append("inner-body")
    except KeyError:
        log.append("inner-handler")
    else:
        log.append("inner-else")
print(log)
log = []
try:
    try:
        print("inner")
    except ValueError:
        print("inner-handler")
    else:
        raise KeyError
    finally:
        log.append("fin")
except KeyError:
    log.append("caught-outer")
print(log)
flag = 0
try:
    flag = 1
except ValueError:
    flag = 2
else:
    def pick(a):
        return a * 2
    flag = pick(21)
print(flag)
print(pick(1))
def h():
    log = [0]
    try:
        log.append(1)
    except ValueError:
        log.append(9)
    else:
        return log
    finally:
        print("fin")
print(h())
