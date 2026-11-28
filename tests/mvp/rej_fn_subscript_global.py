# mvp: reject:not assigned in this function
x = [1]
def f():
    x[0] = 2
f()
print(x)
