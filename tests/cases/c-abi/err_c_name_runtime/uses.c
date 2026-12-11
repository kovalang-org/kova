// Declared here, not in `c.h`: a call into kova's runtime itself.
void kova_panic(const char *reason, const char *at);

void give_up(void) { kova_panic("given up", "uses.c"); }
