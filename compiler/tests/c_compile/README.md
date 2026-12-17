# Cold C compile receipt

Two manifests list the larger source second and put the filenames in reverse lexical order. A native recorder selected through `PATH` captures `argv[0]`, the remaining compile arguments, and the complete effective environment before delegating to the same GCC in both legs. Only the output and dependency-file argument values are replaced by roles; environment entries are compared in name order. A compiler present only in a relative `PATH` entry under the source directory must not be selected. The successful build compares both object files, including debug bytes, and compares returned object order with the system link's input order. The other build has two bad sources and compares the complete first source-slot diagnostic. Each comparison kind has a tampered row that must not match.

The receipt needs Linux x86-64 and the system GCC. Run it with `python3 tools/test.py fast --only compiler-receipts`.
