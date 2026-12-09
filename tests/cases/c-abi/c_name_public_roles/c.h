// A C macro and a C linker label independently occupy bridge spellings.
#ifndef __ARO_EMULATE__
#define kova_c_call_5_rolesbump 71
#endif
static inline unsigned int bump(unsigned int n) { return n + 1; }
static inline unsigned int step(unsigned int n) { return n + 2; }

// The actual C compiler can also see a concatenated, escaped assembler label.
#ifndef __ARO_EMULATE__
static unsigned int decoy(unsigned int n) __asm__("\153ova_c_call_" "5_roleslift");
static unsigned int decoy(unsigned int n) { return n + 3; }
static inline unsigned int lift(unsigned int n) { return decoy(n); }
#else
static inline unsigned int lift(unsigned int n) { return n + 3; }
#endif
