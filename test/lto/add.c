// The C half of `main.zig` (fork issue #9). It is called from Zig and calls back into Zig, so that
// `-flto=thin` has something to optimize across the language boundary.
int lto_zig_twice(int x);
int lto_zig_hidden(int x);
int lto_zig_tls(void);

int lto_c_add(int a, int b) {
    return a + lto_zig_twice(b);
}

int lto_c_all(int x) {
    return lto_zig_hidden(x) + lto_zig_tls();
}
