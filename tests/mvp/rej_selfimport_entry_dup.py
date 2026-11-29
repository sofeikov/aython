# mvp: reject:defined in multiple classes
import rej_selfimport_entry_dup as dup


class C:
    def read(self):
        return 1
