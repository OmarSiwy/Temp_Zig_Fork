// One of two C files with the same name (fork issue #12): their objects have one basename, so a
// linker cannot order them by it.
int util_a(int x) { return x + 1; }
