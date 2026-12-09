// Stand-in for a written main_plain: CRT -> main -> Kova start-up and program.
extern void kova_start(void);

int main(void) {
    kova_start();
    return 42;
}
