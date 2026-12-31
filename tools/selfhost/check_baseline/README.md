# Linux x86-64 command checks, without installed std sidecars

These are independent expectations, not a cache. Only the frozen Zig ReleaseFast compiler and case runner from `2dabda44b17ed670bff1783f3aec3f1e72bf2d24` produced them. The fixtures and command ratchet are from `8d1a0694ee3884a9fa05050fb304464f0d4fdd36`, except `security/err_der_std_only`, recaptured after `59b97a39562685b8f1452fa5661601914bc1bff5` added two declaration diagnostics. The producer hashes are in `check_baseline.py`. The runtime hash covers `tree_inputs` of the adjacent runtime as staged: directory permissions 0755, no commit receipt, std image or packs. The compiler used its embedded std. No bootstrap overrides or results from the compiler under test enter these expectations.

Frozen parity reads `lib/std` from the producer commit above (`git archive`, so the commit must be available locally). Checked-body records include byte spans: even a comment in the checkout's std can move them without a compiler change. Only parity uses those sources, with two edits: in the two generated Unicode tables a NUL before an octal digit is written `\x00`, since `\0` there no longer compiles, and a callback, declared `export fn` then, is a `c fn`, with spaces after `c` that keep the spans. The compiler under test first writes a std declarations image from them, bound to its build and to the digest of exactly those files. It needs the image to replay warm checks: when it checks std from source, it shares the package's arena and reuses no summaries. No expectation comes from the image. Parity therefore does not cover checks that read std from source without an image; for Kova's compiler only the `std-prefix-diff` lane of a `full --candidate` run does. The independent inventory sweep still checks the checkout's std.

Two fresh installations in different directories ran all four commands through `record_case.sh`, with pinned fixture times, isolated homes, empty caches and umask 022. The absent-sidecar probe checked the std origin and both link forms. Both recordings agreed on every field below, including the default test exits (314 successes, 403 failures), which also matched the ordinary snapshots. Only successful default tests authorize runs and C hosts. No case was skipped.

Retired `collections/err_list`, `effects/err_fs_create_mode`, `effects/err_process`, `effects/err_reading`, `expressions/err_geometry_vector_habits`, `expressions/err_math_squares`, `http/err_http`, `security/err_random`, `strings/err_strings_build`, `strings/err_utf8_alias`, `strings/parse_radix_ascii`, `tooling/err_fix_let_types`: diagnostics deliberately changed after the frozen reference: std rules that refused valid code were removed.

Retired `collections/err_list`, `concurrency/err_mutex`, `effects/err_fs_lock`, `expressions/err_go_declarations`, `modules/err_cmd_test_roots`, `modules/err_names`, `modules/err_type_habit_sites`, `strings/err_strings_build`, `tooling/err_syntax_declared_types`: advice for failed lookups changed after the frozen recording.

Retired another 14 fixtures after removing migration diagnostics, including two with comment-only changes.

Retired `c-abi/err_c_call_mark_unreached`, `c-abi/err_c_structs`, `doc/err_doc_broken_manifest`, `effects/path_matches`, `errors/err_errors`, `expressions/err_floats`, `expressions/err_geometry_vector_constraints`, `expressions/err_type_path_calls`, `memory/err_arrays`, `memory/err_writable_let`, `modules/err_near_names`, `tooling/err_habit_receivers`: failed lookups now show matching standard library declarations; new search terms also change documentation and source line numbers.

Retired `tooling/err_habit_forms` after removing its example of the retired concurrent loop spelling.

Retired 54 fixtures whose diagnostics changed or whose only purpose was to test the removed spelling advice.

Retired `c-abi/err_c_call_mark_missing`, `c-abi/err_c_names`, `c-abi/ptr_of_named_bytes`, `concurrency/spawn_view_item_and_owned_slice`, `control-flow/err_loops`, `control-flow/iterator_capture_place`, `control-flow/match_variant_members`, `errors/err_narrowing`, `errors/narrowing`, `expressions/declared_generic_arithmetic`, `expressions/err_consts`, `expressions/err_struct_defaults`, `generics/interfaces`, `memory/err_maybe_place_second_name`, `memory/err_views`: their files changed since the recording.

Retired `c-abi/err_c_callbacks`, `control-flow/err_match`, `control-flow/err_match_number`, `control-flow/err_var`, `control-flow/err_variants`, `encoding/err_embedded_decode_fix`, `errors/err_optionals`, `errors/err_take_error_part_moved`, `errors/err_try`, `expressions/err_bitwise`, `expressions/err_empty_container_constants`, `expressions/err_enums`, `expressions/err_operators`, `generics/err_callback_interface`, `memory/err_let_once`, `memory/err_own`, `memory/err_view_field_moved_twice`, `memory/err_view_temp_optional_array`, `modules/err_cmd_import`, `security/err_der_std_only_unreached`, `strings/err_string_append`: a refused program whose report has other text now.

Retired `c-abi/err_c_check_header_borrow`, `collections/err_slice_method_parens`, `collections/err_user_len_method_parens`, `control-flow/err_if`, `control-flow/err_increment`, `control-flow/err_iterator_held_read_escape`, `control-flow/err_iterator_result_escape`, `control-flow/err_match_statements`, `control-flow/err_reversed_runs`, `encoding/err_serde_written_cascade`, `errors/err_narrowed_value_method`, `errors/err_result_dot_value`, `errors/err_result_optional_success_view`, `expressions/err_body_integer_overflow`, `expressions/err_known_shift_amount`, `memory/err_nested_nullable_escape`, `memory/err_writable_let_types`, `modules/err_import_paths`, `modules/err_naming`, `modules/err_sibling_file_import`, `modules/err_sibling_import_local`, `modules/err_sibling_import_wrong_member`, `regex/regex_limit_class`, `regex/regex_limit_depth`, `regex/regex_limit_length`, `regex/regex_limit_size`, `strings/err_string_open`, `tooling/err_syntax`, `tooling/err_syntax_declared`: prints the same, only the recorded inner data of a refused program differs.

Retired `c-abi/err_c_fn_pointers`, `c-abi/err_c_numbers`: their macOS snapshots are refreshed for the new checker, and the fixture digest covers them.

Retired `c-abi/c_unnamed_bitfield_records`, `memory/err_indirect`, `memory/err_pack`, `memory/indirect_plain`, `memory/narrowed_optional_array_store_bounds`, `modules/err_import_apply_words`, `native/bool_join_threading`, `native/dev_core_scalar`, `native/native_shape_bytes_optstruct_store`, `native/native_shape_optional_result_borrowed_for_let`, `tooling/err_optional_mut_parameter`: the place of an assignment is read before its value, on purpose, so `i = step(i)` visits what it uses in another order. Exit status and output are unchanged. The second check of `native/dev_core_scalar`, which reuses the first's results, still matched and went with its case.

Retired `regex/regex_class_table`, `regex/regex_parse`: their files changed since the recording, as they test `std::regex`'s own tables, which are kept in another form.

Retired `errors/optionals`: it declares a type named `Pin`, which kept its files from being formatted and given their types. Now they are, so its sources changed.

Retired `doc/doc_c_marks`: the list of a package's names has the module `kova_toml`, so the output that the case holds changed.

Retired `control-flow/branch_let_guards`, `control-flow/err_branch_let_only_use`: the rule they test is gone: a `var` whose starting value a branch replaces is legal. The first runs on as part of `control-flow/var_then_branch`.

Retired `modules/err_manifest`: a manifest's `targets` line, which it holds, is no error now, and the advice for an unknown line names that key.

Retired `c-abi/c_asm`, `c-abi/c_call_mark_callbacks`, `c-abi/c_call_mark_handoff_entries`, `c-abi/c_call_mark_reach`, `c-abi/c_callback_char`, `c-abi/c_callback_null_pointees`, `c-abi/c_constructor_heap`, `c-abi/c_constructors`, `c-abi/c_entry_float_saves`, `c-abi/c_entry_narrow_stack`, `c-abi/c_inline_sources`, `c-abi/c_library`, `c-abi/c_library_dlclose`, `c-abi/c_library_sections`, `c-abi/c_library_sections_thread`, `c-abi/c_long_double_records`, `c-abi/c_name_adapters`, `c-abi/c_name_public_bridge`, `c-abi/c_name_public_callbacks`, `c-abi/c_name_public_roles`, `c-abi/c_narrow_args_program`, `c-abi/c_other_target_build`, `c-abi/c_test_constructor_export`, `c-abi/c_threaded_io_note`, `c-abi/c_zero_width_bitfield_disputed`, `c-abi/c_zero_width_bitfield_unions`, `c-abi/err_c_callback_char`, `c-abi/err_c_defined_twice`, `c-abi/err_c_lib_defined_twice`, `c-abi/err_c_link_std_names`, `c-abi/err_c_name_runtime`, `c-abi/err_export_c`, `c-abi/err_export_handles`, `c-abi/err_export_io`, `c-abi/err_export_optional_byte_slice`, `c-abi/err_iterator_c_interface_export`, `c-abi/export_const`, `c-abi/export_host_locks`, `c-abi/export_slices`, `control-flow/err_iterators`, `expressions/math_library`, `memory/err_cycle_walks`, `memory/err_recursive_export`, `memory/record_snapshot_raw_reads`, `modules/err_export`, `modules/err_export_macro`, `modules/err_export_prefix`, `modules/err_type_alias_declarations`, `modules/export_names`, `modules/export_none`, `modules/export_unlisted`, `native/native_marked_kova_callback`, `native/unrolled_loop_state`, `programs/calc`, `tooling/err_export_optional_mut_parameter`, `tooling/err_export_optional_mut_parameter_existing_len`: what is declared for C is spelled `export c fn`, `c fn` and so on now, so their files changed.

Retired `regex/regex_conformance`, `regex/regex_conformance_go_1`, `regex/regex_conformance_go_2`, `regex/regex_dfa_differential_1`, `regex/regex_dfa_differential_2`, `regex/regex_dfa_differential_3`, `regex/regex_dfa_differential_4`, `regex/regex_dfa_differential_5`, `regex/regex_dfa_differential_6`, `regex/regex_dfa_differential_7`, `regex/regex_dfa_differential_8`, `regex/regex_groups`: they name the largest `usize` as `usize.MAX`, not by its 64-bit value, so that they build where one has 32 bits.

Retired `tooling/report`: the sample now counts code points for padding and tests a multibyte name.

Retired `c-abi/err_c_left_out_header` and `c-abi/err_c_left_out_nested`: the fix now covers header-only packages and external SDKs.

Updated the `c-abi/c_link_pie` fixture digest after verifying that only `needs.txt` changed, adding Android to the target list. Linux commands and expectations are unchanged.

Updated 129 fixture digests after verifying the old digests, names, modes and links, and matching each changed input byte for byte with the formatter's output or, for four files it cannot parse, checking that only comment lines changed and their words match. No recorded output changed.

Retired `tooling/err_format_first_line` and `tooling/err_apply_in_copy`: the first intentionally leaves code unformatted and the second records a repaired file whose comment now breaks elsewhere.

Retired `encoding/err_embedded_decode_alias_fix`: its signatures named serde types by their full paths, which now require the imported name.

Retired `c-abi/err_c_global_macro` and `c-abi/err_c_stderr`: suggested C setters now avoid shadowing variables in the assignment.

The retained checks cover 456 cases.

## Reading the index

`checks.tsv` lists every member of each group, in fixture order within a case. The fixture digest covers names, modes, links, directory entries and file contents of everything but `expected.txt` and `expected-docs.txt`: those are what a case should print, not something `check` reads. The last line of `expected.txt`, the exit code, is still compared with `test_exit`. The digests covered both files once; each was replaced only after the old one had matched the same files, and no recorded stream, exit code or change was touched. The literal label and one-based occurrence identify a `check` in the absent lane. The planner independently checks argv, order and obligation against the fixture and `cases-ratchet.tsv`.

| Command shape | Equal | Prerequisite state |
| --- | ---: | ---: |
| Explicit `tests.txt` check | 3 | 12 |
| Default release check | 37 | 397 |
| Formatter writes | 16 | 0 |
| Format probe | 447 | 0 |

All 503 equality results and 409 prerequisites include the full reference observation. Only the resulting files are required to match at prerequisites. The two later formatter writes in `tooling/fmt_range_pattern` are health checks, not equality results. The separately pinned warm-array comparison and the rules for missing checked-body evidence still apply.

`-` means empty bytes. Other stdout, stderr and bodies cells are SHA-256 keys into `streams.tsv.xz`: each line is the key, a tab and a JSON string encoding the exact UTF-8 bytes. Only `world` and `cache` observations were removed from checked-bodies v3. To inspect a stream from this directory:

```sh
key=$(awk -F '\t' 'NR == 2 {print $11}' checks.tsv)
xzcat streams.tsv.xz | grep "^$key" | cut -f2- | python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin))'
```

`changes` is an absolute delta from the bound fixture and empty scratch directory, not from the previous command. A digest names a regular 0644 file in `files/`. `cwd` denotes the exact absolute target requested by `effects/files_cwd/runs.txt`: the original `input/effects/files_cwd` in that run's lane. No file contents or link text are masked.

## Cross-checks

- All 15 explicit checks agree with their snapshot sections. `tooling/other_target` reports the invalid `linux-amd64` spelling on stderr with exit 2. The other checks have empty stderr.
- Of 434 default checks, 246 succeed silently. The other 188 report the default snapshot diagnostics, without the `fix of` reports that `test --fixes` adds.
- All 447 format probes are silent. Only `modules/dev_unused_imports` prints warnings on both formatter writes.
- `modules/err_import_apply` adds three imports, `modules/err_import_apply_unused` removes unused imports in three files. The next check sees each repair, the fresh formatter copy does not. `modules/err_import_apply_words` declines the repair without writing.
- Both observations in `c-abi/c_cc_unstartable` preserve the bytes of `cc` and `not-a-program` without their executable bits. `c-abi/err_c_left_out_link` records a regular copy of the linked header. The cwd link above is the only scratch change.

There is no update command. A mismatch needs investigation against the fixture and the independent expectation, not a new recording of the implementation being tested.
