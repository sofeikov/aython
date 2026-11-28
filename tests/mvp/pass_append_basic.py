# mvp: pass
write_file("tests/mvp/tmp_write_append_basic.txt", "")
n = append_file("tests/mvp/tmp_write_append_basic.txt", "hello\n")
print(n)
print(read_file("tests/mvp/tmp_write_append_basic.txt"))
m = append_file("tests/mvp/tmp_write_append_basic.txt", "world\n")
print(m)
print(read_file("tests/mvp/tmp_write_append_basic.txt"))
