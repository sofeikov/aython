# mvp: reject:nested comprehension
a = [[y for y in x] for x in [[1]]]
print(a)
