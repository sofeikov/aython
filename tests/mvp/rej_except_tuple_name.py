# mvp: reject:except kind
try:
    print(1 // 0)
except (ValueError, undefined_name):
    print(2)
