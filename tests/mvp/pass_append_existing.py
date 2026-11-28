# mvp: pass
write_file("tests/mvp/tmp_write_append_existing.txt", "abc")
append_file("tests/mvp/tmp_write_append_existing.txt", "def")
print(read_file("tests/mvp/tmp_write_append_existing.txt"))
