// What `TARGET_OS_SIMULATOR` selects differs between the two SDKs that `ios-arm64` stands for.
#if TARGET_OS_SIMULATOR
typedef long size;
typedef void (*item)(void);
void fill(int *at);
int simulated(void);
#else
typedef int size;
typedef int item;
void fill(const int *at);
#endif
size width(void);
int same(void);
