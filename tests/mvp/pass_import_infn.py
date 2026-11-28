# mvp: pass
import inc_import_infn_helper

print(inc_import_infn_helper.double(4))

VALUE = 99


def use_all(flag):
    from inc_import_infn_vars import VALUE
    from inc_import_infn_helper import double
    from inc_import_infn_helper import with_default
    from inc_import_infn_helper import Counter
    print(VALUE)
    print(double(21))
    if flag:
        from inc_import_infn_vars import VALUE as V2
        print(V2)
    else:
        print(VALUE + 1)
    total = 0
    for i in [1, 2, 3]:
        from inc_import_infn_helper import double as d2
        total = total + d2(i)
    print(total)
    print(with_default(1))
    print(with_default(1, 2))
    c = Counter()
    print(c.read())
    d = Counter(10)
    print(d.read())
    return VALUE + double(1)


print(use_all(True))
print(use_all(False))
print(VALUE)
