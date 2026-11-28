# mvp: pass
n = write_file("tests/mvp/tmp_write_basic.txt", "hello\n")
print(n)
print(read_file("tests/mvp/tmp_write_basic.txt"))
