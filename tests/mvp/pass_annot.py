# mvp: pass
def add(x: int, y: int) -> int:
    total: int = x + y
    return total

def greet(name: str) -> str:
    return name

count: int = 0
count = add(2, 3)
print(count)
print(greet("hi"))
label: str
label = "done"
print(label)
mapping: dict[str, int] = {}
mapping["a"] = 1
print(mapping)
print(add(10, 20))
lonely: float
