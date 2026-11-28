# mvp: skip
VALUE = 41


def fib(n):
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)


def greet(name):
    return "hi " + name


def double(n):
    return n + n


def call_twice(n):
    return double(n) + double(n)


def with_default(a, b=10):
    return a + b


def sum_all(*args):
    total = 0
    for v in args:
        total = total + v
    return total


if VALUE == 41:
    def cond_val():
        return with_default(1)


print("helper top")
if __name__ == "__main__":
    print("helper main")
else:
    print("helper not main")
