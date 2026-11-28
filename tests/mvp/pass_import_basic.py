# mvp: pass
import inc_import_helper
from inc_import_helper import fib as f2
from inc_import_helper import VALUE

print(VALUE)
print(inc_import_helper.VALUE)
print(inc_import_helper.fib(10))
print(f2(10))
print(inc_import_helper.greet("bob"))
print(inc_import_helper.call_twice(21))
print(inc_import_helper.with_default(5))
print(inc_import_helper.with_default(5, 1))
print(inc_import_helper.with_default(a=7))
print(inc_import_helper.sum_all(1, 2, 3))
print(inc_import_helper.sum_all(*[4, 5]))
print(inc_import_helper.cond_val())
if __name__ == "__main__":
    print("entry main")
else:
    print("entry imported")
