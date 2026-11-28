# mvp: pass
write_file("tests/mvp/tmp_write_truncate.txt", "longer content here")
print(read_file("tests/mvp/tmp_write_truncate.txt"))
n = write_file("tests/mvp/tmp_write_truncate.txt", "short")
print(n)
print(read_file("tests/mvp/tmp_write_truncate.txt"))
