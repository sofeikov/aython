# mvp: reject:multiple comprehension generators
a = [y for x in [[1]] for y in x]
print(a)
