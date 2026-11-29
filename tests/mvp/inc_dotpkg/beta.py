# mvp: skip
import inc_dotpkg.alpha

TAG = "beta"
BVAL = inc_dotpkg.alpha.VALUE + 1


def triple(n):
    return inc_dotpkg.alpha.double(n) + n


BN = __name__
