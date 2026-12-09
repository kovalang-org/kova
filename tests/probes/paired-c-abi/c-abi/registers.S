/* Each target's half: x86-64's (SysV), then arm64's (AAPCS64, and Apple's where it differs from
   it), with the same functions where the conventions share the property tested. */
#if defined(__x86_64__)
.text
.globl narrow_args
.type narrow_args,@function
narrow_args:
    xorl %eax, %eax
    cmpl $-1, %edi       # x86-64 SysV plain char is signed with default CC flags
    jne .Lnarrow_end
    cmpl $-128, %esi
    jne .Lnarrow_end
    cmpl $255, %edx
    jne .Lnarrow_end
    cmpl $-32768, %ecx
    jne .Lnarrow_end
    cmpl $65535, %r8d
    jne .Lnarrow_end
    cmpl $1, %r9d
    sete %al
.Lnarrow_end:
    ret
.size narrow_args, .-narrow_args

# Put valid values in the declared low bits, and garbage above them.
.macro dirty name, bits
.globl \name
.type \name,@function
\name:
    movabsq $\bits, %rax
    ret
.size \name, .-\name
.endm
dirty dirty_s8,    0x456789abcdef1280
dirty dirty_u8,    0x456789abcdef12ff
dirty dirty_s16,   0x456789abcdef8000
dirty dirty_u16,   0x456789abcdefffff
dirty dirty_char,  0x456789abcdef12ff
dirty dirty_bool,  0x456789abcdef1201
dirty dirty_false, 0x456789abcdef1200

# Check the call boundary and clobber every volatile register (except RAX,
# the result), including all XMM homes used by the allocator.
.globl clobber
.type clobber,@function
clobber:
    movl %edi, %eax
    movq %rsp, %r11
    andl $15, %r11d
    cmpl $8, %r11d
    jne .Lbad_align
    xorl %edi, %edi
    xorl %esi, %esi
    xorl %edx, %edx
    xorl %ecx, %ecx
    xorl %r8d, %r8d
    xorl %r9d, %r9d
    xorl %r10d, %r10d
    xorl %r11d, %r11d
    .irp i,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
    pxor %xmm\i, %xmm\i
    .endr
    ret
.Lbad_align:
    xorl %eax, %eax
    ret
.size clobber, .-clobber
.section .note.GNU-stack,"",@progbits

.text
.globl va_banks
.type va_banks,@function
va_banks:
    movzbl %al, %eax
    ret
.size va_banks, .-va_banks

# Calling through C's symbol name must bind the native entry. The GPR high
# bits (and unused stack bytes) are deliberately garbage; only the narrow
# parts belong to the declared arguments. Both registers and stack spill.
.macro inbound name, frame
.globl \name
.type \name,@function
\name:
    subq $\frame, %rsp
    movabsq $0x12345678ffffff80, %rdi
    movabsq $0x123456780000ffff, %rsi
    movabsq $0x12345678ffff8000, %rdx
    movabsq $0x12345678000000ff, %rcx
    movabsq $0x1234567800000001, %r8
    movabsq $0x1234567800000002, %r9
    movabsq $0x12345678ffffff81, %rax
    movq %rax, (%rsp)
    call abi_inbound@PLT
    addq $\frame, %rsp
    ret
.size \name, .-\name
.endm
inbound inbound_narrow, 24
# This legacy caller leaves RSP misaligned by 8 at the call. The adapter
# must preserve the stack argument and align its own call into Kova.
inbound inbound_unaligned, 16
#elif defined(__aarch64__)
// A function's start and end: Mach-O names a C symbol with a leading `_` and has no ELF
// type or size.
#ifdef __APPLE__
#define C_NAME(name) _##name
.macro func name
.globl _\name
.p2align 2
_\name:
.endm
.macro endfunc name
.endm
#else
#define C_NAME(name) name
.macro func name
.globl \name
.type \name,%function
\name:
.endm
.macro endfunc name
.size \name, .-\name
.endm
#endif
.text
#ifdef __APPLE__
// Apple's caller extends a narrow argument to 32 bits, which its callee may rely on: check
// all 32 (plain char is signed here).
func narrow_args
    cmn w0, #1
    b.ne 1f
    cmn w1, #128
    b.ne 1f
    cmp w2, #255
    b.ne 1f
    cmn w3, #8, lsl #12
    b.ne 1f
    mov w10, #65535
    cmp w4, w10
    b.ne 1f
    cmp w5, #1
    cset w0, eq
    ret
1:  mov w0, #0
    ret
endfunc narrow_args
#else
// AAPCS64 leaves a narrow argument's bits above its type unspecified, so the callee extends
// it (plain char is unsigned here).
func narrow_args
    and w9, w0, #0xff
    cmp w9, #255
    b.ne 1f
    sxtb w9, w1
    cmn w9, #128
    b.ne 1f
    and w9, w2, #0xff
    cmp w9, #255
    b.ne 1f
    sxth w9, w3
    cmn w9, #8, lsl #12
    b.ne 1f
    and w9, w4, #0xffff
    mov w10, #65535
    cmp w9, w10
    b.ne 1f
    and w9, w5, #0xff
    cmp w9, #1
    cset w0, eq
    ret
1:  mov w0, #0
    ret
endfunc narrow_args
#endif

// Put valid values in the declared low bits, and garbage above them: a result's bits above
// its type are unspecified on Apple's platforms too.
.macro dirty name, bits
func \name
    movz x0, #((\bits) & 0xffff)
    movk x0, #(((\bits) >> 16) & 0xffff), lsl #16
    movk x0, #(((\bits) >> 32) & 0xffff), lsl #32
    movk x0, #(((\bits) >> 48) & 0xffff), lsl #48
    ret
endfunc \name
.endm
dirty dirty_s8,    0x456789abcdef1280
dirty dirty_u8,    0x456789abcdef12ff
dirty dirty_s16,   0x456789abcdef8000
dirty dirty_u16,   0x456789abcdefffff
dirty dirty_char,  0x456789abcdef12ff
dirty dirty_bool,  0x456789abcdef1201
dirty dirty_false, 0x456789abcdef1200

// Clobber every register a C callee may: x1-x17 (x0 is the result; Apple's platforms reserve
// x18), v0-v7 and v16-v31 whole, and the upper halves of v8-v15, whose low halves alone C
// preserves.
func clobber
    .irp i,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17
    mov x\i, xzr
    .endr
    .irp i,0,1,2,3,4,5,6,7,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    movi v\i\().2d, #0
    .endr
    .irp i,8,9,10,11,12,13,14,15
    mov v\i\().d[1], xzr
    .endr
    ret
endfunc clobber

// Calling through C's symbol name must bind the native entry. The bits above each narrow
// argument are deliberately garbage; only the declared low bits belong to it. Each value's
// low 32 bits are also extended, as an Apple caller leaves them: the garbage is above those.
.macro wide reg, bits
    movz \reg, #((\bits) & 0xffff)
    movk \reg, #(((\bits) >> 16) & 0xffff), lsl #16
    movk \reg, #(((\bits) >> 32) & 0xffff), lsl #32
    movk \reg, #(((\bits) >> 48) & 0xffff), lsl #48
.endm
func inbound_narrow
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    wide x0, 0x12345678ffffff80
    wide x1, 0x123456780000ffff
    wide x2, 0x12345678ffff8000
    wide x3, 0x12345678000000ff
    wide x4, 0x1234567800000001
    wide x5, 0x1234567800000002
    wide x6, 0x12345678ffffff81
    bl C_NAME(abi_inbound)
    ldp x29, x30, [sp], #16
    ret
endfunc inbound_narrow
#ifndef __APPLE__
.section .note.GNU-stack,"",%progbits
#endif
#endif
