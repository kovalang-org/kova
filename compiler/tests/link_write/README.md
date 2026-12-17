# Written link files receipt

The receipt writes the files of recorded links with the port's linker (`link`) and compares each with the file the build wrote, byte for byte:

- each recorded written link (`link-I.ksl`, and `archive-I.ksl` from an install without runtime indexes, whose archives it first reduces to the runtime objects the program's names keep): the executable, a static ELF one for Linux and a Mach-O one for macOS, signature and UUID included, with the build's (`../plain/product-I`);
- for a link that took the installed runtime index: the runtime objects the index at `--bin` selects for the program's names, encoded as the recorded link holds them, with its second run. The recording names neither the runtime's mode nor its backend, so each installed index of the target is tried, and the line names the one that matched. Each index's compiler digest is its own;
- every runtime index the install at `--bin` carries (x86-64 and arm64 Linux, macOS), written again from the bundle beside it, with the installed file;
- each recorded system link's relocatable object (`system-I.ksx`), ELF for Linux and Mach-O for macOS, with the build's (`system-I.o`).

`receipt` prints one line per file, then the counts of expected, matched, skipped and unmatched objects, runtime indexes, indexed runtimes and executables, and fails if any is unmatched. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova tools/selfhost/seam_smoke.kova "$work/plain"
python3 -B tools/selfhost/seam_fixtures.py --archive zig-out/bin/kova tools/selfhost/seam_smoke.kova "$work/archive"
python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova tests/cases/c-abi/c_narrow_args_program "$work/c"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/link_write
compiler/tests/link_write/kova-out/release/link_write receipt --bin zig-out/bin "$work"/*/one/*.ksl "$work"/*/one/system-*.ksx
rm -r -- "$work"
```

## Cold system C link

On Linux x86-64, the receipt also runs `--cold CAPTURES STD` with captures from `generate_c_link.py` and the source tree at `lib/std`. The generator builds each input with a fresh cache and a GCC observer. The port reads the package manifest, takes the laid image and aliases from KSX, and uses the install's runtime object as an input. The rows that reach the linker do not use recorded C objects, driver argv or outcome to make the program.

- `c-narrow` compares export roots and the retained C code.
- `c-link-dev` and `c-link-release` add a second C source and a `std::math` call to `c_link`. They cover package source order, two std slots supplied in reverse order, the multi-member math join, and `-lz` before the driver trailing flags.
- `c-link-absent` compares the driver's nonzero exit and both streams, with no product.
- `c-plain` goes through the single-package name checks and links a weak definition beside a strong one.
- `c-dependency-slots` compiles C and preprocessed assembly from the root and C from a local dependency. Both packages ask for `m`, so the sole `-lm` follows `-lz`. The link uses the full package preflight with checked headers; it compares each object, the observed link argv and the executable.
- `duplicate-sources`, `duplicate-std` and `runtime-name` compare complete pre-link stderr from the reference compiler. They cover common and weak symbols, reserved names, assembler labels distinct from C spellings, same-source diagnostic order, std C definitions, and a runtime definition taking priority over an earlier use and over a duplicate. Their laid Kova image is an input from `c-plain` (the Kova source is identical). Neither compiler may launch the final link, and the port must refuse before writing the Kova link object.

The observer captures actual argv and environment on both sides, including the bare driver name at joins and at the system link. Private paths become source, module, object or output labels; argv order, the driver name and the installed runtime path are compared as written. Environment rows are sorted by entry because the tool receives a map. The receipt checks that every source has compiled before any join launches, then compares join and link launch order. It compares the source and joined objects, `kova-code.o`, and each written executable byte for byte, and rejects reordered argv and altered environment, outcome and byte rows. Header-check compilations belong to C declaration checking and are not link inputs. The port runs from an input-only KSX and an installed runtime before opening the expected rows. Other targets report each cold-link case as skipped before opening its capture.

### First C source error

`root-source-error` and `dependency-source-error` reuse the dependency fixture, with errors in multiple source slots. The first broken slot belongs to the root in one case and to the dependency in the other. Later broken sources are larger: the reference schedules by size, but reports in link-slot order. Each receipt checks the reported slot against the observed successful objects and compares the live C compiler output followed by the single manifest diagnostic and its fix. Both compilers attempt every slot. The observer compares argv, environment and the inventory of objects that compiled, not source launch order, and checks that no final link launched. Each compared row rejects tampering.

### C name origins

- `runtime-origins` makes an export compete with a weak source definition, a source definition with a header declaration, a header declaration with a source reference, and a source reference with a side-file reference. It also checks that runtime clashes precede duplicate definitions and covers asm labels and dependency advice.
- `header-definitions` checks a header's function defined by two sources and the side file, a variable defined by two sources, and the different advice when the header only declares a duplicate name.
- `export-dependencies` checks an export against std C and another against a C source that includes a definition from the header. It also checks a root source against a dependency's and two dependency sources against each other. A dependency's reached C import cannot bind to an export taking real `Io`; an unreached declaration doesn't cause a diagnostic.

These rows start at the pre-link diagnostic boundary. The failed builds supply checked module rows, C tables, and compiled source and side objects as inputs only. The driver reads the package manifests and derives the linked side slots from the checked wrapper uses. The Kova driver builds its own linkage-only image with exports and a reached foreign import for `export-dependencies`, and compiles the math slot. The other cases use an empty image. No case reads a captured image or diagnostic text to build the port's inputs. Only ordered diagnostic blocks and their summary are compared; changing each block must fail the comparison. Neither compiler may launch the final link.

### Failed system links

The failed-link rows start with checked header rows, compiled source and side objects, and an input-only system image. The port writes its object, runs the driver, and compares its own diagnostic bytes with a separate reference build. Both builds must launch the final link and neither may write the program. Each compared block rejects altered bytes. Live rows run GCC with its default GNU ld or with `-fuse-ld=lld`, in the C locale. Rows skip by name before opening captures: the route requires Linux x86-64, and `archive-lld` also requires LLD in the driver's search path.

- `archive-gnu` and `archive-lld` use the same two archives with a conflicting member the linker never takes, a source clash, an export clash, and two diagnostics at the same manifest site ordered by the reported members' names within each library.
- `missing-c-libs` reports both manifest locations that ask for one library, with separate dependency advice. It distinguishes one library name from a longer name with the same prefix.
- `undefined-c` checks a missing declared function and a missing non-static inline definition called through the side object. `header-link-definition` checks a header definition that the linker finds again in an archive passed by the driver, not listed in the manifest.
- `partial-link-report` preserves all output when a second linker line is not explained. `linker-stdout` preserves both streams even when every error in stderr is explained. `raw-link-report` exercises the fallback when nothing is classified.
- `report-boundaries` supplies a controlled report to both builds and compares the diagnostics they generate. It checks the extent of the detail text and the byte boundaries of LLD archive paths and continuation lines without relying on a particular linker release.

`seam_corpus.py` captures every row that reaches the written link or the system link; `--host macos` captures Mach-O links and objects (the `c-*` rows). The fast receipt records on this host only, so it compares ELF objects; a Mach-O object is compared from a macOS capture. The receipt reads a capture from any host on Linux, and a Linux install carries every target's runtime archives and indexes. The runtime objects are compared with the install at `--bin`, though, and an arm64 Linux install builds its own arm64 Linux runtime with outlined atomics where an x86-64 install inlines them: for an arm64 Linux capture, give `--bin` that install's `kova-runtime/aarch64-linux-musl` (a macOS capture matches an x86-64 Linux install's macOS runtime).

### Cold library composition

The library rows take checked headers, unaliased emitted fragments and the installed library runtime as inputs. They select packages from the manifests, compile root and dependency C, reserve private names from both the objects and the C driver's preprocessor, and generate both headers' side files. Only the dependency side file defines a wrapper and joins the library. Its private name collides with a macro only GCC sees, and a root C symbol takes the first alias prefix. The public export calls through a private callback and through the renamed side wrapper.

`library-bridge` compares side text, C objects, observed argv and assembly order, the Kova-written object, joined member, archive, shared library and public header. `library-runtime-name` places two runtime clashes at the same dependency source slot and also introduces ordinary duplicates. `library-duplicates` compares the ordinary export and source diagnostics without those runtime clashes. `library-header-clash` must refuse before side compilation; `library-side-error` compares both headers' assertions and fixes in check order, including the dependency-relative location of a failed macro-field assertion. All refusals leave both the output set and the library tool pipeline untouched. Each comparison refuses a changed expectation. The route refuses non-Linux-x86-64 hosts, cross builds, sanitizers and std C; the separate assembly receipt exercises prepared std C inputs.
