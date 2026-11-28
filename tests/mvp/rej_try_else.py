# mvp: reject:try-else
try:
    print(1)
except ValueError:
    print(2)
else:
    print(3)
