#if TARGET_OS_IOS
#if TARGET_OS_SIMULATOR
typedef long size;
#else
typedef int size;
#endif
size width(void);
#endif
int same(void);
