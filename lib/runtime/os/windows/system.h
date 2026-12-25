// What Windows says of itself before `os/sys.h`.

// Kova's code keeps System V's convention on x86-64, where C for Windows has one of its own. On
// arm64 the two are the same.
#if defined(__x86_64__)
#define KOVA_ABI __attribute__((sysv_abi))
#endif

#define KOVA_SYS_CAN_DENY 1
