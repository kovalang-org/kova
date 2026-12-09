// Never compiled: `kova build` writes no library for this case, whose `export fn` is in a
// module that isn't public.
int main(void) {
    return 0;
}
