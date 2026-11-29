# mvp: reject:circular import
X = 1
from rej_selfimport_from import X

print(X)
