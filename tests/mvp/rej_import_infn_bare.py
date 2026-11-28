# mvp: reject:not assigned in this function
import inc_import_infn_vars


def f():
    import inc_import_infn_vars
    print(inc_import_infn_vars.VALUE)


print(1)
