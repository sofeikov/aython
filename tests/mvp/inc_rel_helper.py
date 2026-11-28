# mvp: skip
VALUE = 41
MODNAME = __name__


def double(n):
    return n + n


def greet(name):
    return "hi " + name


def call_twice(n):
    return double(n) + double(n)


print("rel helper top")
if __name__ == "__main__":
    print("rel helper main")
else:
    print("rel helper imported")
