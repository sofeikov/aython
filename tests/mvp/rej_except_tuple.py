# mvp: reject:except kind
try:
    print(1 // 0)
except (ValueError, TypeError):
    print(2)
