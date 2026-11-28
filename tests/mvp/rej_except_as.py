# mvp: reject:except-as
try:
    print(1 // 0)
except ZeroDivisionError as e:
    print(2)
