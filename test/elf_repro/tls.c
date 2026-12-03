// Two thread-local variables reached through the general-dynamic model: a pair of GOT entries each.
// `b` is not at offset zero of the TLS block, so an offset entry that was never written shows.
__thread int a = 11;
__thread int b = 22;
int get_a(void) { return a; }
int get_b(void) { return b; }
