# mvp: pass
print([[y for y in x] for x in [[1, 2], [3]]])
print([[[z for z in y] for y in x] for x in [[[1], [2]], [[3]]]])
print([{k: k for k in x} for x in [[1, 2], [3]]])
print([{k for k in x} for x in [[1, 2], [3]]])
print([[y + 1 for y in x if y > 1] for x in [[1, 2], [3]]])
print([[a * b for b in [1, 2]] for a in [3, 4]])
s = [[y for y in x] for x in [[1]]]
print(s)
