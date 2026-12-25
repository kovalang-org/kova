/* kova: what GCC's and Clang's <cpuid.h> share. Only the declarations are read: the code is the C compiler's own. */
#ifndef __KOVA_CPUID_H
#define __KOVA_CPUID_H

#ifndef __x86_64__
#error this header is for x86 only
#endif

#define bit_SSE3 0x00000001
#define bit_PCLMUL 0x00000002
#define bit_SSSE3 0x00000200
#define bit_FMA 0x00001000
#define bit_CMPXCHG16B 0x00002000
#define bit_SSE4_1 0x00080000
#define bit_SSE4_2 0x00100000
#define bit_MOVBE 0x00400000
#define bit_POPCNT 0x00800000
#define bit_AES 0x02000000
#define bit_XSAVE 0x04000000
#define bit_OSXSAVE 0x08000000
#define bit_AVX 0x10000000
#define bit_F16C 0x20000000
#define bit_RDRND 0x40000000
#define bit_CMPXCHG8B 0x00000100
#define bit_CMOV 0x00008000
#define bit_MMX 0x00800000
#define bit_FXSAVE 0x01000000
#define bit_SSE 0x02000000
#define bit_SSE2 0x04000000
#define bit_FSGSBASE 0x00000001
#define bit_SGX 0x00000004
#define bit_BMI 0x00000008
#define bit_HLE 0x00000010
#define bit_AVX2 0x00000020
#define bit_BMI2 0x00000100
#define bit_RTM 0x00000800
#define bit_AVX512F 0x00010000
#define bit_AVX512DQ 0x00020000
#define bit_RDSEED 0x00040000
#define bit_ADX 0x00080000
#define bit_AVX512IFMA 0x00200000
#define bit_CLFLUSHOPT 0x00800000
#define bit_CLWB 0x01000000
#define bit_AVX512CD 0x10000000
#define bit_SHA 0x20000000
#define bit_AVX512BW 0x40000000
#define bit_AVX512VL 0x80000000
#define bit_AVX512VBMI 0x00000002
#define bit_OSPKE 0x00000010
#define bit_WAITPKG 0x00000020
#define bit_AVX512VBMI2 0x00000040
#define bit_SHSTK 0x00000080
#define bit_GFNI 0x00000100
#define bit_VAES 0x00000200
#define bit_VPCLMULQDQ 0x00000400
#define bit_AVX512VNNI 0x00000800
#define bit_AVX512BITALG 0x00001000
#define bit_AVX512VPOPCNTDQ 0x00004000
#define bit_RDPID 0x00400000
#define bit_CLDEMOTE 0x02000000
#define bit_MOVDIRI 0x08000000
#define bit_MOVDIR64B 0x10000000
#define bit_ENQCMD 0x20000000
#define bit_UINTR 0x00000020
#define bit_AVX512VP2INTERSECT 0x00000100
#define bit_SERIALIZE 0x00004000
#define bit_TSXLDTRK 0x00010000
#define bit_PCONFIG 0x00040000
#define bit_IBT 0x00100000
#define bit_AVX512FP16 0x00800000
#define bit_SHA512 0x00000001
#define bit_SM3 0x00000002
#define bit_SM4 0x00000004
#define bit_RAOINT 0x00000008
#define bit_AVXVNNI 0x00000010
#define bit_AVX512BF16 0x00000020
#define bit_CMPCCXADD 0x00000080
#define bit_HRESET 0x00400000
#define bit_AVXIFMA 0x00800000
#define bit_AVXVNNIINT8 0x00000010
#define bit_AVXNECONVERT 0x00000020
#define bit_AVXVNNIINT16 0x00000400
#define bit_PREFETCHI 0x00004000
#define bit_AVX10 0x00080000
#define bit_XSAVEOPT 0x00000001
#define bit_XSAVEC 0x00000002
#define bit_XSAVES 0x00000008
#define bit_PTWRITE 0x00000010
#define bit_LAHF_LM 0x00000001
#define bit_ABM 0x00000020
#define bit_LZCNT 0x00000020
#define bit_SSE4a 0x00000040
#define bit_PRFCHW 0x00000100
#define bit_XOP 0x00000800
#define bit_LWP 0x00008000
#define bit_FMA4 0x00010000
#define bit_TBM 0x00200000
#define bit_MWAITX 0x20000000
#define bit_MMXEXT 0x00400000
#define bit_LM 0x20000000
#define bit_3DNOWP 0x40000000
#define bit_3DNOW 0x80000000
#define bit_CLZERO 0x00000001
#define bit_WBNOINVD 0x00000200

#define __cpuid(__leaf, __eax, __ebx, __ecx, __edx) \
    __asm__("cpuid" : "=a"(__eax), "=b"(__ebx), "=c"(__ecx), "=d"(__edx) : "0"(__leaf))
#define __cpuid_count(__leaf, __count, __eax, __ebx, __ecx, __edx) \
    __asm__("cpuid" : "=a"(__eax), "=b"(__ebx), "=c"(__ecx), "=d"(__edx) : "0"(__leaf), "2"(__count))

static __inline unsigned int __get_cpuid_max(unsigned int __leaf, unsigned int *__sig) { return 0; }
static __inline int __get_cpuid(unsigned int __leaf, unsigned int *__eax, unsigned int *__ebx, unsigned int *__ecx,
                                unsigned int *__edx) { return 0; }
static __inline int __get_cpuid_count(unsigned int __leaf, unsigned int __subleaf, unsigned int *__eax,
                                      unsigned int *__ebx, unsigned int *__ecx, unsigned int *__edx) { return 0; }

#endif
