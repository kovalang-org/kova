# Installed std prefix

`std_prefix receipt IMAGE STD_DIR STD_INDEX CAPTURE...` reads a Zig install's `kova-runtime/std-prefix.image` with the Kova reader (`checker::Prefix`, opened through `std_assets::PrefixImage`) and compares what a check decides from it with the `lib/std` it was written from (`STD_DIR`), with the `std-index.bin` its build wrote (`STD_INDEX`, `-` for none) and with seam captures made by that install. Each `CAPTURE` is a capture's `one` directory. Each line counts expected, matched, skipped and unmatched rows and names the first unmatched one; the driver exits nonzero when a row is unmatched.

Once, for the image:

- **image and refusals:** the image opens under the stamp it carries, and each change another build would make is refused, so the check produces the library from source instead: another stamp (another compiler, target or format version), a truncated file, another list of std's files (one fewer, which numbers the scope and link rows otherwise), another set of C modules (which moves the directory), a row section whose last end is not its own (another row layout), and a scope count past the files.
- **damaged type rows:** an image whose `std::Slice` type row has a changed byte still opens (opening reads no row), and the type store refuses the row where it is read: its demand fails, a row naming it (an instance of `std::Slice`) isn't decoded either, `[]u8` is erred, the store reports the row (`TypeStore.damaged`), and nothing panics; appending, replaying or editing a row that depends on the damaged row does not install it. With row 0 damaged, the store opens, keeps the first failure it sees, and refuses to make an array that needs the std origin. The intact image gives `[]u8`.
- **damaged buckets:** changing only a made or name bucket's check doesn't prevent open, but a lookup refuses both a would-be hit and a would-be miss. A bucket with a correct check and unread trailing entries is also refused, and a failed name claim adds nothing. A corrupt `fn()` bucket is refused even before the first package type; aborting a type job drops its rows and keys but preserves the damage verdict.
- **retry from source:** declaration intake compares the staged diagnostics and edits of an installed check with those from the actual `std::testing` source. A damaged type, made bucket, name bucket, link, scope or import-member row gives only the source result. A type-name bucket damaged during alias expansion leaves an error in `TypeStore.prefix_status()`, not a missing-name diagnostic. A clean image stays on the installed route, and a failed source attempt is final. This exercises the library retry boundary, not a complete command or std image producer.
- **std index, Kova vs the build's** (with `STD_INDEX`): the index of std's bodies a build carries, made by the Kova parser from `STD_DIR` (each file that parses cleanly: where its bodies are and what they name, of the names of the functions that wait for a module) and encoded by the Kova codec (`parser::encode`), equal file by file (`parser::decode`) and byte for byte to the build's. An install carries the index inside `kova`, so fast runs without it; the build leaves it in its `.zig-cache/o/*/std-index.bin` (the one whose std text matches).
- **parts, source vs image:** each file of std read from `STD_DIR` by the Kova parser, its parts for the reach (`checker::index`: the implements entries and functions that wait for another module, what each names, and the places that could name each function), equal to the image's link row of that file.

Per capture:

- **std modules, linked and bound:** the reach of std walked over the image's link rows from the capture's own files (`checker::Reach`) gives the modules the check links (`std_link` of `front-0.ksf`, empty for a check that neither emits nor checks completely) and those whose C tables the image binds (`std_bound`: the reached modules of std's files with `import c`), and std's module list equals the recorded one.
- **scope rows of std's files with C:** the image's scope row of each file of std with `import c`, in file order, encoded as the `front-0.ksd` scope row the check recorded after its own files', byte for byte.
- **parse and import diagnostics and edits:** declaration intake (`checker::collect_scopes`) with the image as the library: an import of a std declaration in place of its module (`import std::testing::expect`) is repaired from the image's import members. Compared line by line with the start of `front-0.tsv`; the rows after the last one this pass writes are the later passes' and are skipped, the first of them named.
- **prefix functions, image vs recorded** (`core-0.ksc` section 8, the prefix functions the check changed): each one's stub and template rows read from the image in its own form (`seam::read_prefix_function`: objects by offset, item runs in place, C prototypes bound to std's files) into the recorded module, then encoded with every object it reaches and compared byte for byte with the recorded row (`seam::encode_prefix_function`). Carried from the recorded row, because later passes write them: the body key (the capture's receipt's), `reached` (the call walk's), and the parameters a later pass lowers to be passed by address (`by_ref` and `read_only`, of the function's and its anonymous functions' parameters; the count is printed). Skipped, with their counts printed: a function linked from a pack (its body is the pack record's boundary, not the template's), and one whose body calls a function with type arguments, when its row differs (the check's specialization rewrites those calls to its instances).

Not compared: the image's signature, constant, layout and closed index rows beyond the type store's reads (`types_slice`, `symbols`); a template's calls, generic uses, function entries and C names, which the check's call walk and C uses consume; the header fingerprints of the image's C modules (no C table reader here).

From the repository root, with `KOVA` a ReleaseFast install built from this tree (`python3 tools/test.py fast --only selfhost` leaves one in `zig-out/release-fast`) and `STD_INDEX` a `std-index.bin` of its std text, or `-`:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py "$KOVA" tests/cases/programs/hello "$work/hello"
python3 -B tools/selfhost/seam_fixtures.py --no-prefix "$KOVA" tests/cases/programs/hello "$work/hello-source"
python3 -B tools/selfhost/seam_fixtures.py --invalid "$KOVA" tests/cases/modules/err_import "$work/err_import"
python3 -B tools/selfhost/seam_fixtures.py --pack "$KOVA" tests/cases/programs/wordfreq "$work/pack-wordfreq"
python3 -B tools/selfhost/seam_fixtures.py "$KOVA" bench/http_tls/kova "$work/http_tls"
prefix=$(dirname "$(dirname "$KOVA")") stash=$PWD/vendor/kstash/linux-x86_64
CC="cc -L$prefix/lib -L$stash" CPATH="$prefix/include:$stash" "$KOVA" build --release compiler/tests/std_prefix
compiler/tests/std_prefix/kova-out/release/std_prefix receipt "$(dirname "$KOVA")/kova-runtime/std-prefix.image" lib/std \
  "$STD_INDEX" "$work"/*/one
rm -r -- "$work"
```

`python3 tools/test.py fast` runs it (`receipt.toml`) on the install it builds `compiler/` with.
