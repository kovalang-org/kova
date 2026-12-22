# Linux x86-64 command checks, without installed std sidecars

These are independent expectations, not a cache. Only the frozen Zig ReleaseFast compiler and case runner from `2dabda44b17ed670bff1783f3aec3f1e72bf2d24` produced them. The fixtures and command ratchet are from `8d1a0694ee3884a9fa05050fb304464f0d4fdd36`, except `security/err_der_std_only`, recaptured after `59b97a39562685b8f1452fa5661601914bc1bff5` added two declaration diagnostics. The producer hashes are in `check_baseline.py`. The runtime hash covers `tree_inputs` of the adjacent runtime as staged: directory permissions 0755, no commit receipt, std image or packs. The compiler used its embedded std. No bootstrap overrides or results from the compiler under test enter these expectations.

Frozen parity reads `lib/std` from the producer commit above (`git archive`, so the commit must be available locally). Checked-body records include byte spans: even a comment in the checkout's std can move them without a compiler change. Only parity uses those sources. The compiler under test first writes a std declarations image from them, bound to its build and to the digest of exactly those files. It needs the image to replay warm checks: when it checks std from source, it shares the package's arena and reuses no summaries. No expectation comes from the image. Parity therefore does not cover checks that read std from source without an image; no lane does ([what no lane checks](../../gate/README.md#what-no-lane-checks)). The independent inventory sweep still checks the checkout's std.

Two fresh installations in different directories ran all four commands through `record_case.sh`, with pinned fixture times, isolated homes, empty caches and umask 022. The absent-sidecar probe checked the std origin and both link forms. Both recordings agreed on every field below, including the default test exits (314 successes, 403 failures), which also matched the ordinary snapshots. Only successful default tests authorize runs and C hosts. No case was skipped.

Retired `collections/err_list`, `effects/err_fs_create_mode`, `effects/err_process`, `effects/err_reading`, `expressions/err_geometry_vector_habits`, `expressions/err_math_squares`, `http/err_http`, `security/err_random`, `strings/err_strings_build`, `strings/err_utf8_alias`, `strings/parse_radix_ascii`, `tooling/err_fix_let_types`: diagnostics deliberately changed after the frozen reference: std rules that refused valid code were removed.

Retired `collections/err_list`, `concurrency/err_mutex`, `effects/err_fs_lock`, `expressions/err_go_declarations`, `modules/err_cmd_test_roots`, `modules/err_names`, `modules/err_type_habit_sites`, `strings/err_strings_build`, `tooling/err_syntax_declared_types`: advice for failed lookups changed after the frozen recording.

Retired another 14 fixtures after removing migration diagnostics, including two with comment-only changes.

Retired `c-abi/err_c_call_mark_unreached`, `c-abi/err_c_structs`, `doc/err_doc_broken_manifest`, `effects/path_matches`, `errors/err_errors`, `expressions/err_floats`, `expressions/err_geometry_vector_constraints`, `expressions/err_type_path_calls`, `memory/err_arrays`, `memory/err_writable_let`, `modules/err_near_names`, `tooling/err_habit_receivers`: failed lookups now show matching standard library declarations; new search terms also change documentation and source line numbers.

Retired `tooling/err_habit_forms` after removing its example of the retired concurrent loop spelling.

Retired 54 fixtures whose diagnostics changed or whose only purpose was to test the removed spelling advice. The retained checks cover 617 cases.

The fixture digests of `c-abi/c_cc_unstartable`, `expressions/math_library` and `security/crypto_own_hacl` were renewed after an edit to a comment in each one's `kova.toml`. The recorded results are the originals.

## Reading the index

`checks.tsv` lists every member of each group, in fixture order within a case. The fixture digest covers names, modes, links, directory entries and file contents. The literal label and one-based occurrence identify a `check` in the absent lane. The planner independently checks argv, order and obligation against the fixture and `cases-ratchet.tsv`.

| Command shape | Equal | Prerequisite state |
| --- | ---: | ---: |
| Explicit `tests.txt` check | 3 | 17 |
| Default release check | 46 | 530 |
| Formatter writes | 18 | 0 |
| Format probe | 607 | 0 |

All 674 equality results and 547 prerequisites include the full reference observation. Only the resulting files are required to match at prerequisites. The two later formatter writes in `tooling/fmt_range_pattern` are health checks, not equality results. The separately pinned warm-array comparison and the rules for missing checked-body evidence still apply.

`-` means empty bytes. Other stdout, stderr and bodies cells are SHA-256 keys into `streams.tsv.xz`: each line is the key, a tab and a JSON string encoding the exact UTF-8 bytes. Only `world` and `cache` observations were removed from checked-bodies v3. To inspect a stream from this directory:

```sh
key=$(awk -F '\t' 'NR == 2 {print $11}' checks.tsv)
xzcat streams.tsv.xz | grep "^$key" | cut -f2- | python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin))'
```

`changes` is an absolute delta from the bound fixture and empty scratch directory, not from the previous command. A digest names a regular 0644 file in `files/`. `cwd` denotes the exact absolute target requested by `effects/files_cwd/runs.txt`: the original `input/effects/files_cwd` in that run's lane. No file contents or link text are masked.

## Cross-checks

- All 20 explicit checks agree with their snapshot sections. `tooling/other_target` reports the invalid `linux-amd64` spelling on stderr with exit 2. The other checks have empty stderr.
- Of 576 default checks, 304 succeed silently. The other 272 report the default snapshot diagnostics: 126 complete sections and 146 before the additional `fix of` reports made by `test --fixes`.
- Only `tooling/err_format_first_line` reports a format diagnostic. The other 606 probes are silent. Only `modules/dev_unused_imports` prints warnings on both formatter writes.
- `modules/err_import_apply` adds three imports, `modules/err_import_apply_unused` removes unused imports in three files and `tooling/err_apply_in_copy` adds `own`. The next check sees each repair, the fresh formatter copy does not. `modules/err_import_apply_words` declines the repair without writing.
- Both observations in `c-abi/c_cc_unstartable` preserve the bytes of `cc` and `not-a-program` without their executable bits. `c-abi/err_c_left_out_link` records a regular copy of the linked header. The cwd link above is the only scratch change.

There is no update command. A mismatch needs investigation against the fixture and the independent expectation, not a new recording of the implementation being tested.
