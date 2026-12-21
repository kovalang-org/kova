#!/usr/bin/env python3
"""Kova's one test entry point (tools/gate/README.md, "tools/test.py").

  fast   The working-tree change itself, on any branch: does it build, is it formatted and lint-clean, do
         its own units and its own cases pass (those it touches and those it routes to), as fast as it can,
         since everyone who changes the code runs it. On x86-64 Linux main's compiler-package lane runs
         the whole package, receipts, command comparison and crash checks. Allow minutes including
         bootstrap; see tools/gate/README.md for measurements. The scheduled runs cover the broader checks
         (`main` every 30 minutes, `full` nightly, on GitHub-hosted runners):
         kova check of every case (main's kova-check lane), linux-arm64 beyond the changed cases (main's
         linux-arm64 lane; a change to the lane's own tooling runs a sample), checked-heap, sanitized-runtime
         and written-static over a runtime change's routed cases (main's checking-heap, sanitized-runtime and
         written-static lanes), the documentation examples after a compiler change (main's check-docs
         lane), every Zig unit after a runtime change (main's debug-units lane), the runtime's C suite beyond
         this machine (main's runtime-conformance lane, on each CI machine), the self-checking programs
         but after a change to their generator (main's value-fuzz lane), the differential, the fuzzers and
         the native probes. fast notes each one the change routes, and --only STEP runs it by hand. A commit
         that adds to fast or widens a step states the step's measured cost and what it catches that the
         scheduled runs would catch too late (tools/gate/README.md, "Working-tree checks"). It runs on a Mac too, its cases as the macOS lane's passes; what checks
         x86-64 Linux alone says it didn't run.
  main   Whole-corpus checks and diff-routed lanes on a commit of main.
  full   Every lane on a commit of main.

main and full run from the main checkout only, one at a time per repository: a second run waits.

Use --dry-run to show the plan or -v for commands and detailed output.
Don't wrap this script in heavy.sh: checks take their own tokens.
"""

import argparse
import ast
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from contextlib import contextmanager, nullcontext
import fcntl
import hashlib
import io
import json
import os
from dataclasses import dataclass, field, replace
from functools import partial
from pathlib import Path
import re
import resource
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid

# ── Routing: which change runs which check ───────────────────────────────────────────────────
# The single table for fast and the batch engine. A route matches a
# changed path (from the repository root) by `paths`, from its start; with `lines`, only where
# an added or removed line of that path matches too. `\1` in `cases` and `probes` is the
# path's first group.
#   cases   `fast`: case name filters for its scoped case run
#   case_globs  `fast`: fixture globs under tests/cases; select the containing cases
#   case_text  `fast`: text whose presence in a case's snapshot (expected*.txt) selects that case
#   probes  `fast`: native-probes name prefixes, for a change to a probe's own files alone (its directory, the
#           case source it builds); a change a probe checks from outside routes main's native-probes instead
#   fast    `fast`: extra checks: 'build' (the compiler, installed), 'units' (Zig unit tests, of the changed areas:
#           unit_filters), 'api' (std/API.txt),
#           'checked-heap', 'sanitized-runtime' (those modes over the changed and routed cases),
#           'value-fuzz' (soundness/value_fuzz.py, seeds FAST_VALUE_SEEDS: a change to the generator itself),
#           'cli-smoke' (one item per CLI-output consumer), 'check' (`kova check` of the changed and routed
#           cases; main's kova-check checks every case),
#           'docs' (check_docs.py), 'std-check' (std's own source),
#           'check sample' (the 'check' step over target_cases.sample of every subject too),
#           'probe-c' (tests/probes/compile_c.py: every probe C host of the runtime still compiles, x86-64 and
#           arm64 Linux, nothing run),
#           'runtime-conformance' (runtime_conformance.py: the runtime's C suite on this host; with
#           --only runtime-conformance also for aarch64 Linux under qemu-user where it is installed, and for
#           aarch64 macOS built only with an SDK),
#           'heavy-queue' (gate/check_heavy.py: heavy.sh's queue, on a private one),
#           'linux-arm64 cases' (the target lane under qemu-user over the cases the diff touches or --filter adds),
#           'linux-arm64' (the same, and a fixed sample of the cases its ratchet names as passing,
#           target_cases.sample, 3 a subject)
#   hand    `fast`: checks the route would add that `fast` leaves to the scheduled main run, which covers them
#           (HAND says where); fast notes each, and runs it with --only STEP: 'docs' (check_docs.py: every
#           documentation example, with the changed compiler), 'check sample' (kova check of
#           target_cases.sample over every subject), 'linux-arm64' (above), 'linux-arm64 corpus' (the lane over
#           every case), 'checked-heap', 'sanitized-runtime', 'written-static' (over the routed cases; main's lanes
#           of the first two add them: main_cases), 'units' (every Zig unit test, after a runtime change, whose own
#           suite is runtime-conformance), 'runtime-conformance targets' (that suite for arm64 Linux and macOS)
#   python  `fast`, and the batch's python-tests beside GATE_PYTHON: folders of Python unit tests
#   gate    main: lanes beyond the always-on checks (GATE_ALWAYS)
C_ABI = ('c_library', 'export', 'cabi')
RUNTIME_LANES = frozenset({'sanitized-runtime', 'written-static', 'runtime-probes'})
DRIVER_CORE = r'src/driver/(?:route|fragment_cache_test|plan_receipt)\.zig$'
CORE_SOURCE = (r'compiler/(?:cmd/kova/|src/(?:(?:core|mir|checked)/|start\.|native_|target_route|route_gap|check_report))|'
               rf'(?:src/(?:core|mir)/.*\.zig$|src/driver/(?:core_oracle|diagnose)\.zig$|{DRIVER_CORE}'
               r'|src/(?:main|facts|value_types|checked_walk)\.zig$)')
# Writers of the build/test/diagnostic contract, not the whole driver or checker.
CLI_OUTPUT = (r'src/(?:(?:main|diag|io_failure|native/report)\.zig|driver/'
              r'(?:cli|target|diagnose|test_selection|test_replay|run_tests|core_oracle|programs|'
              r'build_outputs|library|link_report|native_build|route)\.zig)$')


@dataclass(frozen=True)
class Route:
    why: str
    paths: str
    lines: str | None = None
    cases: tuple = ()
    case_globs: tuple = ()
    case_text: tuple = ()
    probes: tuple = ()
    fast: frozenset = frozenset()
    hand: frozenset = frozenset()
    drivers: tuple = ()
    python: tuple = ()
    gate: frozenset = frozenset()


# The Python unit-test folders the batch python-tests lane runs; `fast` runs them for a tools change.
GATE_PYTHON = ('tools/gate', 'tools')
PYTHON_ONLY = {'py-' + Path(folder).name: folder for folder in (*GATE_PYTHON, 'tests/probes')}
PYTHON_ONLY['selfhost-units'] = 'tools/selfhost'
ZIG_INTEGRATIONS = {
    'tools/gate': ('zig fmt', ['test_test_cli.Fast.test_zig_format_checks_the_whole_snapshot_without_rewriting']),
    'tools': ('arm64 assembler and C ABI tables', ['test_arm64_encodings', 'test_c_abi_tables']),
}
FIXTURE_SCHEMA = 'tools/selfhost/fixture-schema.txt'


def fixture_schema_sources():
    """The paths whose edit can change the seam fixtures' committed wire schema: its printer, the build step and
    codec, and the file of each type it describes, which the entry's Zig type name gives (`checker.tables.Signature`:
    src/checker/tables.zig). A type that enters the schema does so through a field of a type already in it."""
    root = Path(__file__).resolve().parents[1]
    files = {'build.zig', FIXTURE_SCHEMA, 'src/fixture_schema.zig', 'src/checker/std_prefix_wire.zig',
             'src/driver/fixture_rows.zig'}
    schema = root / FIXTURE_SCHEMA
    for line in schema.read_text().splitlines() if schema.is_file() else ():
        if line[:1] in ('', ' ', '#'):
            continue
        # A generic's name holds its arguments' names too: `enums.EnumSet(core.opt_policy.Pass)`.
        for name in re.findall(r'[A-Za-z_][\w.]*', line.split(' ', 1)[0]):
            parts = name.split('.')
            files.update(next(([path] for k in range(len(parts) - 1, 0, -1)
                               if (root / (path := 'src/' + '/'.join(parts[:k]) + '.zig')).is_file()), []))
    return '(?:' + '|'.join(re.escape(path) for path in sorted(files)) + ')$'


# Kova modules split several former files (notably the driver, instruction
# encoders and checker). Match their contracts, including tests and generated
# inputs, without selecting Zig unit tests for changes to the Kova package.
KOVA_NATIVE = (r'compiler/src/(?:(?:abi|core|lower|mir|native|opt|image|link|target)/|native_|cross_cc|target_route'
               r'|sanitized_image|c_build/system_link|(?:build|run|test)_command|test_cache|backend_report|route_gap'
               r'|library_outputs|checker/target_limit|seam/fragment_hashes)')
KOVA_ABI = r'compiler/src/(?:abi/|core/(?:c_entries|(?:plan_)?foreign))'
KOVA_CLI = (r'compiler/(?:cmd/kova/|src/(?:start\.|command_|\w+_command\.|\w+_report\.|diag/|host/io_failure'
            r'|test_|build_outputs|library_outputs|output_products|native_|target_route|route_gap|core/backend_report'
            r'|build_package_c|c_build/cross|c_objects|format_probe|package_io|hosted/launch|sanitized_image'
            r'|source_std|std_executable|std_units|checker/target_limit))')

ROUTES = (
    Route('compiler source', r'(?:src/|lib/|vendor/|build(?:_runtime)?\.zig)(?!.*\.md$)', fast=frozenset({'units', 'build'}),
          hand=frozenset({'docs'}), gate=frozenset({'value-fuzz'})),
    Route('C reader archive', r'(?:build\.zig(?:\.zon)?$|src/c_header(?:_\w+)?\.zig$|vendor/(?:aro|cread)/(?!.*\.md$)'
          r'|tools/(?:static_archive\.zig|cread\.py|check_cread_archive\.py)$)', fast=frozenset({'cread-archive'})),
    Route('C table parity', r'(?:compiler/(?:src/c_table/|pilots/c_table/|c\.h$)|src/c_(?:header.*|symbols|target|table_fixture)\.zig$'
          r'|vendor/(?:aro|cread)/(?!.*\.md$)|tools/selfhost/c_table_parity\.py$)', fast=frozenset({'c-table-parity'})),
    # What a program for arm64 Linux is made of: by hand, a sample of the cases that pass there.
    Route('code generation or std', KOVA_NATIVE + rf'|(?:src/(?:core|lower|opt|mir|native|image)(?:/|\.zig$)'
          rf'|{DRIVER_CORE}|src/system_cc\.zig$|lib/std/)(?!.*\.md$)',
          fast=frozenset({'linux-arm64 cases'}), hand=frozenset({'linux-arm64'})),
    # How a program for arm64 Linux is built: by hand, every case, to find new passes too.
    Route('arm64 code', r'compiler/src/(?:abi/arm|native/arm64/|mir/(?:emit_arm64|env)|link/elf|target/|target_route)|'
          r'src/(?:native/arm64/|mir/(?:emit_arm64|arm64_env)\.zig|native/elf\.zig|target\.zig)',
          fast=frozenset({'linux-arm64 cases'}), hand=frozenset({'linux-arm64 corpus'})),
    # The lane's own tooling, which runs and judges the cases: the sample; by hand, every case.
    Route('arm64 case lane', r'(?:src/cases(?:/|\.zig)|tests/targets/|tools/target_cases\.py$)',
          fast=frozenset({'linux-arm64'}), hand=frozenset({'linux-arm64 corpus'})),
    # The case runner's own checks: its check mode over a sample of every subject too.
    Route('case runner', r'src/cases(?:/|\.zig$)|tools/gate/(?:check_cases|run_cases|written_cases|case_cache|case_runtime|case_program|case_snapshot|case_files|case_watch)\.py$',
          fast=frozenset({'check sample'})),
    Route('written runner', r'tools/gate/(?:written_cases|case_program)\.py$', fast=frozenset({'linux-arm64'})),
    # Build the compiler, then test the edited modules (fast_plan's kova_steps).
    Route('compiler package', r'compiler/', fast=frozenset({'compiler-tests'})),
    Route('compiler implementation', r'compiler/(?:src/|cmd/|vendor/|c\.h$|kova\.toml$|.*\.kova$)',
          hand=frozenset({'docs'}), gate=frozenset({'value-fuzz'})),
    # Run edited drivers locally; main checks every driver against compiler changes.
    Route('receipt driver', r'compiler/tests/([^/]+)/'),
    # Core operations are the shared wire contract for lowering, transport and rewrites.
    Route('Core graph rows', r'compiler/src/core/(?:rows|graph)\.kova$',
          drivers=('lower_slice', 'memory_slice', 'native_pipeline', 'rewrite_slice', 'transport_slice')),
    # Public field changes can invalidate settings literals outside the compiler package.
    Route('native settings', r'compiler/src/native_pipeline\.kova$', lines=r'\s*pub \w+:',
          drivers=('body_slice', 'native_pipeline')),
    Route('plan settings', r'compiler/src/core/plan\.kova$', lines=r'\s*pub \w+:',
          drivers=('body_slice', 'native_pipeline', 'transport_slice')),
    Route('compiler receipts', r'tools/selfhost/(?:(?:test_receipts|receipts|routing|seam_fixtures)\.py|seam_smoke\.kova)$',
          fast=frozenset({'compiler-receipts'})),
    # Standalone formatter examples: what it reads (lexer, parser, syntax tree, doc comments) and the command.
    Route('compiler comparison', r'(?:tools/selfhost/|compiler/(?:src/(?:lexer|parser|ast|doc)|cmd/kova_format)/)',
          fast=frozenset({'selfhost'})),
    Route('self-host tools', r'tools/selfhost/', python=('tools/selfhost',)),
    # The seam fixtures' writers and readers follow the checked row types: capture and replay one small program,
    # from source and with the installed std packs.
    Route('seam fixtures', r'(?:src/(?:checked\w*|seam_wire|std_pack|checker/std_prefix_wire|driver/(?:\w+_fixture|fixture_rows)'
          r'|core/(?:backend_fixture|opt/kernel_wire))\.zig|tools/selfhost/(?:seam_(?:fixtures|corpus)\.py|seam_smoke\.kova))$',
          fast=frozenset({'seam-fixtures'})),
    Route('seam fixture schema', fixture_schema_sources(), fast=frozenset({'fixture-schema'})),
    Route('docs', r'(?:docs/.*\.md$|tools/(?:check_docs(?:_integration)?|test_check_docs|unwrap_md)\.py$)',
          fast=frozenset({'docs'})),
    # Each std module's C, built for programs and libraries; a library's object keeps its exports alone.
    Route('std C', r'compiler/src/(?:c_build/|build_package_c|std_|target/cflags|sanitized_image|seam/fragment_hashes)|'
          r'(?:lib/std/.*\.(?:c|h|S|inc)|lib/std/kova\.toml|src/(?:std_c|cflags)\.zig)$',
          cases=('crypto', 'math', 'password')),
    Route('library symbols', r'compiler/src/(?:library_outputs|link/elf_keep)|src/driver/(?:library|elf_keep)\.zig$', cases=C_ABI),
    # Whether a warm build reuses every C object: a flag the cache refuses recompiles all C each build.
    Route('C object cache', r'compiler/src/(?:c_build/|c_objects|c_input|build_package_c|target/cflags)|'
          r'src/(?:objects|cflags|c_cache|c_tools|c_include_closure|host/c_include_trace'
          r'|driver/native_build)\.zig$', gate=frozenset({'native-probes'})),
    # Where C calls and entries are placed: the probe that pairs Kova and C across every shape.
    Route('C calling convention', KOVA_ABI + r'|src/core/(?:abi(?:/|\.zig$)|foreign\.zig$|c_entry\.zig$)', cases=C_ABI,
          gate=frozenset({'native-probes'})),
    # Only the native lanes exercise musl and the macOS SDK on their respective hosts.
    Route('runtime conformance inputs', r'tools/(?:build_runtime|macos_target)\.py$|vendor/runtime/.*\.tar\.xz$|'
          r'compiler/src/target/target\.kova$', gate=frozenset({'runtime-conformance'})),
    Route('runtime conformance suite', r'tools/runtime_conformance\.py$', fast=frozenset({'runtime-conformance'}),
          hand=frozenset({'runtime-conformance targets'}), gate=frozenset({'runtime-conformance'})),
    # The heap the macOS runtime links under names of its own.
    Route('macOS runtime heap', r'(?:vendor/mimalloc/|tools/heap_names\.py$)',
          fast=frozenset({'runtime-conformance'}), hand=frozenset({'runtime-conformance targets'}),
          gate=frozenset({'runtime-conformance'})),
    Route('arm64 instruction vectors', r'compiler/src/abi/arm_encode\.test\.kova$', python=('tools',)),
    Route('tools', r'(?:tools|tests/probes)/.*\.py$', python=GATE_PYTHON),
    # Git hooks are Python scripts without the suffix; tools/test_private_refs.py runs them.
    Route('git hooks', r'tools/hooks/', python=('tools',)),
    # Which jobs a run of one lane starts: tools/gate/test_workflow.py checks it against the lanes' machines.
    Route('CI workflow', r'\.github/workflows/tests\.yml$', python=('tools/gate',)),
    # The host queue's own test (about 15 s, mostly waiting): fast's tools/gate suite leaves it to this route.
    Route('host queue', r'tools/(?:heavy\.sh|gate/(?:check|test)_heavy\.py)$', fast=frozenset({'heavy-queue'})),
    Route('probe tools and fixtures', r'tests/probes/', python=('tests/probes',)),
    # A shared header (static-runtime/layout.h) reaches other probes' hosts.
    Route('probe C hosts', r'tests/probes/(?:[^/]+/[^/]+\.[ch]|compile_c\.py)$', fast=frozenset({'probe-c'})),
    Route('probe C configurations', r'tests/probes/[^/]+/probe\.sh$', lines=r'#\s*c-check:', fast=frozenset({'probe-c'})),
    Route('soundness tools', r'tools/soundness/.*\.py$', python=('tools/soundness',)),
    Route('self-checking programs', r'tools/soundness/(?:value_fuzz\.py$|declines/)', fast=frozenset({'value-fuzz'}),
          gate=frozenset({'value-fuzz'})),
    # A case's change can't change another case's outcome: the target lane runs the changed cases alone.
    # The independent check baseline binds the entire case, including its snapshot.
    Route('case', r'tests/cases/[^/]+/([^/]+)/', cases=(r'\1',), python=('tools/selfhost',),
          fast=frozenset({'checked-heap', 'linux-arm64 cases'})),
    Route('command line and package lookup', r'compiler/(?:cmd/kova/|src/(?:start\.|command_|doc_command|test_selection|std_executable|std_units))|'
          r'src/(?:main\.zig|driver/(?:cli|target|doc)\.zig)$',
          fast=frozenset({'api'}), gate=frozenset({'native-probes'})),
    # buildSearchIndex uses docTopicsModule's top-level Markdown and loadStdEmbedded's Kova sources.
    # Match whole std files: declarations as well as comments affect search and lookup.
    Route('doc lookup and search', r'(?s)(?:compiler/src/doc_(?:api|command|search|topics)(?:\.test)?\.kova|'
          r'src/(?:api|doc_index_gen|driver/doc(?:_search|_topics)?)\.zig'
          r'|docs/[^/]*\.md|lib/std/.*\.kova)\Z', case_globs=('*/*/docs.txt', '*/*/expected-doc.txt')),
    Route('CLI output contract', KOVA_CLI + '|' + CLI_OUTPUT + r'|tools/(?:kova_output|cli_smoke|gate/extras)\.py$',
          fast=frozenset({'cli-smoke'})),
    Route('build outputs', r'compiler/src/(?:build_outputs|library_outputs|output_products)|'
          r'src/driver/(?:build_outputs|library)\.zig$', gate=frozenset({'native-probes'})),
    Route('package initialization', r'compiler/src/(?:package|command_line|init\.)|'
          r'src/(?:package|driver/(?:cli|init))\.zig$', gate=frozenset({'native-probes'})),
    Route('Git dependencies', r'compiler/src/(?:package|command_line|add\.)|'
          r'src/(?:deps|package|driver/(?:add|cli))\.zig$',
          cases=('deps', 'err_manifest', 'doc_deps', 'doc_written_deps', 'doc_written_partial_deps'),
          gate=frozenset({'native-probes'})),
    Route('native probe', r'tests/probes/([^/]+)/', probes=(r'\1',)),
    # These probes build and execute the same source that the cases run hosted.
    *(Route(f'{probe} written fixture', rf'tests/cases/{case}/(?:src/)?main\.kova$', probes=(probe,))
      for case, probe in (
          ('generics/dev_generic_function_value', 'generic-code-value'),
          ('memory/dev_nested_view_error_union', 'nested-view-error-union'),
          ('memory/dev_nullable_writable_place', 'nullable-writable-place'),
      )),
    Route('std', r'lib/std/', cases=('err_module_names', 'err_internals'), fast=frozenset({'api'})),
    # A panic, trace or note names a line of std as `std/<path>:<line>`: an edit that moves it changes that output.
    Route('std source', r'lib/(std/.*\.kova)$', case_text=(r'\1:',), fast=frozenset({'std-check'})),
    Route('CRC tables', r'lib/std/checksum/tables\.kova\Z', cases=('crc_tables',)),
    Route('std public signature', r'lib/std/.*\.kova$', lines=r'\s*pub\b', fast=frozenset({'check'}),
          hand=frozenset({'check sample'})),
    Route('std export fn', r'lib/std/', lines=r'.*\bexport fn\b', cases=C_ABI),
    # Compile the runtime as C with warnings as errors: tty-fatal covers the C library
    # and program layouts, epoll-shared covers epoll with and without sanitizers.
    # A probe's C host binds runtime names; main's runtime-probes lane would be the first to build it.
    Route('runtime', r'lib/runtime/', cases=C_ABI, gate=RUNTIME_LANES | {'runtime-conformance'},
          fast=frozenset({'runtime-conformance', 'probe-c'}),
          hand=frozenset({'checked-heap', 'sanitized-runtime', 'written-static', 'units', 'runtime-conformance targets'})),
    Route('value walks', r'compiler/src/(?:core/|opt/memory|checker/.*(?:format|operators))|'
          r'src/(?:core/(?:clone|display|drop|translate|values|walk)|checker/(?:format|operators))\.zig$',
          gate=frozenset({'runtime-probes'})),
    Route('link or std I/O', r'compiler/src/(?:link/|native_link|native/(?:static_)?link)|'
          r'(?:src/native/(?:static_)?link|lib/std/(?:net|io|fs|task|process)\b)', gate=RUNTIME_LANES),
    Route('lowering, optimiser or native', KOVA_NATIVE + r'|compiler/src/(?:host|hosted|store)/|'
          r'src/(?:lower|opt|mir|native|host|image|system_cc)(?:/|\.zig$)',
          gate=frozenset({'native-probes'})),
    # Syntax, formatting and diagnostic handling can all change the check verdict.
    Route('front end', r'compiler/src/(?:(?:parser|lexer|ast|diag|doc)/|format_probe|fixes|apply[._]|check_report'
          r'|check_command|test_command|source_std|std_headers)|'
          r'src/(?:parser(?:/.*)?|lexer|ast|format|doc|diag|driver/(?:diagnose|fixes))\.zig$',
          fast=frozenset({'check'}), hand=frozenset({'check sample'})),
    Route('checker', r'compiler/src/(?:checker|checked|seam)/|'
          r'src/(?:checker(?:/|\.zig$)|driver/iterator_captures_test\.zig$)',
          fast=frozenset({'check'}), hand=frozenset({'check sample'})),
    Route('move, view or spawn rules', r'compiler/src/checker/|'
          r'src/checker/(?:moves|views|concurrency|held)\.zig$',
          gate=frozenset({'ownership-fuzz'})),
    Route('crypto, x509 or tls', r'lib/std/(?:crypto|x509|tls)/', gate=frozenset({'tls-suites'})),
    Route('bench', r'bench/', python=('bench',), gate=frozenset({'bench'})),
    # A representative few of the HTTP client's and TLS's own cases: the client, its streams and redirects; a
    # handshake each of TLS 1.3 and 1.2, and HTTPS over them; certificate verification, alone and in a handshake.
    # main's tls-suites lane runs the external suites.
    Route('HTTP client', r'lib/std/http/(?:client(?:_stream)?|redirects)\.kova$',
          cases=('=http_client', '=http_client_stream', '=http_client_redirects')),
    Route('TLS', r'lib/std/tls/', cases=('=tls13', '=tls12_flight', '=http_client_tls')),
    Route('certificates', r'lib/std/x509/', cases=('=x509_verify', '=tls13_flight_certificate')),
    # The parser, its limits and the searches, about 11 CPU-s together; main's whole corpus runs the differential and
    # exhaustive cases.
    Route('regex', r'lib/std/regex/', cases=('=regex_limit_length', '=regex_limit_depth', '=regex_limit_repeat',
                                             '=regex_limit_size', '=regex_limit_class', '=regex_parse',
                                             '=regex_search')),
)


@dataclass(frozen=True)
class Lint:
    script: str  # from the repository root
    args: tuple = ()
    each: bool = False  # checks the changed files it reads, given as arguments; else the whole tree


# The lints: checks that read the tree and need no build, each about a second or less (the names headers' checks a
# few seconds on their first compile). Each script declares in `READS` the paths it reads, as a pattern from the repository root,
# and `fast` runs every lint a changed path matches, or its script or test does: what a lint reads is stated once,
# beside the code that reads it, so a file it starts to read or a file added where it reads is routed with no
# table to update. tools/gate/test_test_cli.py checks each READS against the files its lint opens, and that the
# scripts `zig build test-units` runs are lints too.
LINTS = {
    'markdown': Lint('tools/unwrap_md.py', ('--check',), each=True),  # prose one line a paragraph
    'doc-links': Lint('tools/doc_links.py', ('--check',)),  # Markdown links and paths, to what exists
    'src-map': Lint('tools/src_map.py', ('--check',)),  # src/MAP.md is current
    'core-lint': Lint('tools/core_lint.py'),  # checked expression tags, MIR stores' readers
    'table-reads': Lint('tools/table_reads.py'),  # shared declarations through accessors
    'host-lint': Lint('tools/host_lint.py'),  # host code only under src/host/
    'runtime-layout': Lint('tools/runtime_layout.py'),  # the runtime's OS and processor code where they belong
    'std-c-names': Lint('tools/std_c_names.py', ('--check',)),  # each std module's names header is current
    'heap-names': Lint('tools/heap_names.py', ('--check',)),  # the macOS runtime heap's names header is current
}
# Checks that run on every whole main or full run.
GATE_ALWAYS = ('debug-units', 'python-tests', 'kova-check', 'zig-fmt', 'release-build',
               'cases', 'cases-diagnostics', 'difftest', 'checking-heap', 'test-slow', 'check-docs', 'core', 'linux-arm64',
               'macos-arm64', 'c-table-parity')
# Lanes that main routes by change and full always includes.
GATE_TRIGGERED = ('native-probes', 'sanitized-runtime', 'written-static', 'runtime-probes',
                  'ownership-fuzz', 'value-fuzz', 'tls-suites', 'bench', 'runtime-conformance')
FULL_ONLY = ('incremental', 'check-cache', 'fragment-cache', 'native-accept', 'release-units', 'hand-probes', 'matrix', 'release-compile',
             'core-acceptance', 'core-lox', 'facts', 'facts-probes', 'facts-matrix', 'facts-value', 'linux-arm64-16k',
             'std-pack-build', 'std-pack', 'std-pack-diff', 'std-prefix-diff')
SUPPLEMENTAL = ('checked-heap', 'sanitized-runtime', 'written-static')
# The case modes whose main lane runs a fixed set: a route that leaves one to main has the lane add its routed cases.
ROUTED_MODES = frozenset({'checked-heap', 'sanitized-runtime'})
FAST_ONLY = (*PYTHON_ONLY, 'units', 'cases', 'difftest', 'value-fuzz', 'probes', 'check', 'docs', 'private-refs', *LINTS,
             'probe-c', 'cread-archive', 'c-table-parity', 'runtime-conformance', 'heavy-queue', 'zig-fmt', 'std-check', 'core', 'cli-smoke', 'selfhost',
             'compiler-tests', 'compiler-receipts', 'command-ratchet', 'seam-fixtures', 'fixture-schema', *SUPPLEMENTAL, 'linux-arm64')  # the last, each target lane (target_cases.TARGETS)
# The native probes of the runtime lanes: the runtime, its I/O, heap and task support, launch.
RUNTIME_PROBES = ('static-', 'epoll-', 'hosted-', 'checked-heap', 'task-', 'child-pid-detach', 'launch-state',
                  'allocator-family', 'nonblocking-panic', 'tty-fatal', 'system-cc', 'c-ring-host',
                  'value-walk-growth-oom')
# A detached branch commit can run a single lane only for changes to that lane's own tooling.
# Routine inputs (compiler and runtime sources, case packages) don't authorize a whole lane.
RUNNER_CODE = r'(?:src/cases(?:/[^/]+)?\.zig$|tools/gate/chunks\.py$)'
MATRIX_CODE = r'tools/soundness/(?:gen|run|driver|packs|packed|slices|kinds|views|moves|drops|same_call)\.py$'
BUILD_CODE = r'build(?:_runtime)?\.zig(?:\.zon)?$'
LANE_PATHS = {
    'debug-units': BUILD_CODE,
    'c-table-parity': rf'(?:{BUILD_CODE}|tools/selfhost/c_table_parity\.py$|src/c_table_fixture\.zig$)',
    'python-tests': r'(?:tools/.*\.py$|bench/test_.*\.py$|tests/probes/test_.*\.py$)',
    'kova-check': RUNNER_CODE,
    'compiler-package': r'tools/(?:gate/batch|test|selfhost/(?:oracle|formatter_smoke|frontend|compare))\.py$',
    'check-cache': RUNNER_CODE,
    'fragment-cache': RUNNER_CODE,
    'std-pack-build': BUILD_CODE,
    'std-pack': RUNNER_CODE,
    'std-pack-diff': RUNNER_CODE,
    'std-prefix-diff': RUNNER_CODE,
    'release-build': BUILD_CODE,
    'case-containment': (r'(?:src/(?:cases(?:\.zig|/pool\.zig)|host/case_group\.zig)|tools/heavy\.sh|'
                         r'tools/gate/(?:case_containment\.c|(?:check_containment|case_watch|check_cases|case_program)\.py))$'),
    'case-classes': RUNNER_CODE,
    **dict.fromkeys(('cases', 'cases-diagnostics', 'checking-heap', 'sanitized-runtime',
                     'written-static', 'release-compile'), RUNNER_CODE),
    'difftest': r'tools/difftest[^/]*\.(?:py|jsonl)$',
    'runtime-conformance': r'tools/runtime_conformance\.py$',
    'test-slow': BUILD_CODE,
    'check-docs': r'tools/check_docs\.py$',
    'zig-fmt': r'tools/(?:test\.py|gate/batch\.py)$',
    'native-probes': r'tests/probes/.*\.(?:py|sh)$',
    'release-units': BUILD_CODE,
    'native-accept': r'bench/native_accept\.py$',
    'bench': r'tools/gate/extras\.py$',
    'tls-suites': r'tools/tls_suites/.*\.(?:sh|py)$',
    'incremental': r'tools/incremental/.*\.py$',
    'hand-probes': r'tools/soundness/(?:(?:driver|run|packs|packed|slices)\.py$|probes/)',
    'ownership-fuzz': r'tools/soundness/(?:fuzz|driver)\.py$',
    'value-fuzz': r'tools/soundness/(?:value_fuzz\.py$|declines/)',
    'matrix': MATRIX_CODE,
    'facts-matrix': rf'(?:{MATRIX_CODE}|tools/facts_check\.py$)',
    'core': r'tools/core_(?:(?:lint|check|casebook)\.py$|cases/)',
    'core-acceptance': r'tools/core_acceptance\.(?:py|json)$',
    'core-lox': r'(?:tools/core_lox\.py$|bench/scoreboard_inputs\.py$|bench/frozen/oracle/)',
    'facts': r'(?:tools/(?:facts_check|gate/(?:check_cases|run_cases|chunks))\.py$|bench/(?:build_cost|scoreboard_inputs)\.py$)',
    **dict.fromkeys(('facts-probes', 'facts-value'), r'tools/facts_check\.py$'),
    **dict.fromkeys(('linux-arm64', 'linux-arm64-16k', 'macos-arm64'),
                    r'(?:tools/(?:target_cases|remote_run)\.py$|tests/targets/)'),
}
# ─────────────────────────────────────────────────────────────────────────────────────────────

ROOT = Path(__file__).resolve().parents[1]
GATE = ROOT / 'tools/gate'
CHECK_RUNNER = str(GATE / 'check_cases.py')
HEAVY = str(ROOT / 'tools/heavy.sh')
SHARED_BUILD = str(ROOT / 'tools/shared_build.py')
# Where fast installs the ReleaseFast compiler that builds and tests compiler/, and the copy of compiler/ it does so
# in: one each per checkout, kept between runs.
RELEASE_PREFIX = ROOT / 'zig-out/release-fast'
COMPILER_SCRATCH = ROOT / 'zig-out/fast-compiler'
sys.dont_write_bytecode = True
sys.path[:0] = [str(GATE), str(ROOT / 'tools')]
from core_check import routed_sections  # noqa: E402
from chunks import CASE_JOBS, FILTER_FORMS, case_filter, case_paths, case_rows, check_rows, diagnostic_only, select, stage_cases  # noqa: E402
from verdicts import (DIFFTEST, SUMMARY, UNITS, build as build_verdict, c_table as table_verdict,  # noqa: E402
                      cases as case_verdict, completed, excerpt, probe_receipts, require, target_skips)
import cread  # noqa: E402
import verify_switch  # noqa: E402
import native_assets  # noqa: E402
import seed_build  # noqa: E402
import batch  # noqa: E402
import zig_reference  # noqa: E402
import shared_build  # noqa: E402
from target_cases import (DELEGATED, IN_PLACE_LANE, NATIVE, RUN_CHECKOUT, TARGETS,  # noqa: E402
                          RUNNER as target_runner, check as target_check, host_target, load_probe_runner, missing_cross_c_tools,
                          main_checkout, read_ratchet, recordable, sample as target_sample, CHECK_SAMPLE_PER_SUBJECT,
                          TARGET_SAMPLE_PER_SUBJECT)
from process_group import signal_group  # noqa: E402
from shared_host import SHARED_HOST  # noqa: E402
from selfhost.routing import command_ratchet, receipt_selection, test_modules  # noqa: E402

# Whether this is x86-64 Linux, which decides the steps that apply. Where commands run is SHARED_HOST's: on a
# shared development host, which opts in (tools/shared_host.py), they queue in heavy.sh, which shares the host and
# gives the case runner the cgroup it needs; on any other machine they run directly, on Linux in a delegated scope
# of their own, which the case runner needs there too (a Mac shared by several callers takes its turns in
# remote_run.py).
X86_LINUX = host_target() == 'linux-x86_64'
# The steps that check what x86-64 Linux alone has: on another machine they don't run, and say why.
X86_LINUX_STEPS = {
    'core': "x86-64 Linux's core route, against its LLVM oracle",
    'cli-smoke': 'what the lanes read of the command line, including internal recorder output',
    'heavy-queue': "heavy.sh, a shared x86-64 Linux host's queue",
    'python': "the tools' unit tests, written for the x86-64 Linux host most of the tools serve",
    'probes': "the native probes, x86-64 Linux's programs and expectations (`zig build native-probes` skips them "
              'elsewhere)',
}


def lane_passes(lane):
    """A target's lane's passes (target_cases.Native), by the `fast` step that runs each on its machine: `cases` the
    first, a supplemental mode's step the pass in that mode."""
    return {'cases': lane.passes[0], **{flag.removeprefix('--mode='): p for p in lane.passes[1:]
                                        for flag in p.flags if flag.startswith('--mode=')}}


# Where this machine is another target's (the Mac), its lane's passes: each judged against its ratchet over the cases
# it ran, as the lane judges it, since cases there pass as their ratchet says, not all of them; a supplemental mode
# the lane has no pass in doesn't run there. Empty on x86-64 Linux.
HOST_PASSES = lane_passes(NATIVE[host_target()]) if host_target() in NATIVE else {}

# `fast`'s fixed self-checking programs: a regression set, the same seeds each run. Known declines pass.
FAST_VALUE_SEEDS = '0..199'
FAST_VALUE_JOBS = 6
# The routes' `hand` checks, each sampling or sweeping cases the change didn't touch: what it covers, where the
# scheduled main run covers it, the --only step that runs it in `fast`, and what that runs. fast notes the ones the
# change routes.
HAND = {
    'docs': ('the documentation examples', "main's check-docs lane compiles them", 'docs', 'them'),
    'check sample': ('kova check beyond the changed and routed cases', "main's kova-check lane checks every case",
                     'check', 'a sample of every subject'),
    **dict.fromkeys(('linux-arm64', 'linux-arm64 corpus'), (
        'linux-arm64 over every case', "main's linux-arm64 lane runs every case on arm64 Linux", 'linux-arm64',
        'a sample under qemu (every case after a change to how arm64 programs are built or judged)')),
    # main's lanes of these two modes add the routed cases of a route that names them here (main_cases).
    'checked-heap': ('checked-heap over the routed cases', "main's checking-heap lane runs them", 'checked-heap', 'it'),
    'sanitized-runtime': ('sanitized-runtime over the routed cases', "main's sanitized-runtime lane runs them",
                          'sanitized-runtime', 'it'),
    'written-static': ('written-static over the routed cases', "main's written-static lane runs every executable case",
                       'written-static', 'it'),
    'units': ('the Zig unit tests a runtime change could reach', "main's debug-units lane runs every one", 'units',
              'every one'),
    # The build compiles the runtime for both already (the static bundles, macOS's archives), which finds a name the
    # other OS lacks.
    'runtime-conformance targets': ("the runtime's C suite for arm64 Linux and macOS",
                                    "main's runtime-conformance lane runs it on each CI machine",
                                    'runtime-conformance', 'it for both (under qemu, built only with an SDK)'),
}
# The `hand` checks that run whole where a route has them in `fast`: then the plan runs them, and no note says otherwise.
RUN_WHOLE = frozenset({'docs', 'check sample'})
# Set for fast's Python suites: tools/gate/test_heavy.py then leaves heavy.sh's queue to the 'heavy-queue' step.
HEAVY_QUEUE_TEST = 'KOVA_HEAVY_QUEUE_TEST'
VERIFY = '-Dverify-lowered=true'
# The unit tests that read std's sources as data: `std_units`, `std_c`, `std_reach`; `api`; `doc`, `doc_search`, ...
STD_UNIT_TESTS = ('std_', 'api.', 'doc')
# Unit tests outside a file's own area that exercise it, as (paths, test name filter): an integration test lives
# above the code it reaches, so a change on either side of the seam runs it.
SEAM_TESTS = (
    (DRIVER_CORE, 'core.'),
    (r'src/(?:image|system_cc)(?:/|\.zig$)', 'native.'),
    (r'src/(?:core|package_store)(?:/|\.zig$)', 'driver.fragment_cache_test.'),
    (r'src/checker(?:/|\.zig$)', 'driver.iterator_captures_test.'),
    (r'src/driver/iterator_captures_test\.zig$', 'checker.'),
    (r'src/checker/world_tests\.zig$', 'driver.std_units.'),
    (r'src/native/writer\.zig$', 'driver.backend_test.'),
)
# Over this many changed paths, `fast`'s private-reference check scans the whole snapshot: an argument list's bound.
PRIVATE_REFS_PATHS = 2000


def declared_reads(script):
    """The pattern of paths `script` reads, which it declares at its top level as `READS = <string>`."""
    for node in ast.parse((ROOT / script).read_text()).body:
        if isinstance(node, ast.Assign) and [getattr(target, 'id', None) for target in node.targets] == ['READS']:
            return ast.literal_eval(node.value)
    raise SystemExit(f'test.py: {script} declares no READS, the paths it reads')


def lint_trigger(lint):
    """The changed paths that run `lint`: those it reads, and for a whole-tree lint its own script and test."""
    script = Path(lint.script)
    own = () if lint.each else (lint.script, str(script.with_name('test_' + script.name)))
    return re.compile('|'.join([f'(?:{declared_reads(lint.script)})', *(re.escape(path) + '$' for path in own)]))


LINT_PATHS = {name: lint_trigger(lint) for name, lint in LINTS.items()}


def lint_command(name, read=(), root=ROOT):
    """The command of lint `name`; a lint of the files it is given checks `read`."""
    lint = LINTS[name]
    return [sys.executable, '-B', str(root / lint.script), *lint.args, *(read if lint.each else ())]


def whole_lints(root=ROOT):
    """Each lint of the tree at `root` over the whole tree, as main's python-tests lane runs them: `fast` runs one
    only after a change to what it declares it reads, so a wrong declaration, or a lint that fails with no change of
    its own (a new Zig), still turns main red."""
    tracked = [path for path in git('ls-files', '-z', cwd=root).split('\0') if path]
    return {name: lint_command(name, [path for path in tracked if LINT_PATHS[name].match(path)], root)
            for name, lint in LINTS.items() if (root / lint.script).is_file()}


def git(*args, cwd=ROOT, env=None):
    return subprocess.run(['git', *args], cwd=cwd, env=env, check=True, text=True, stdout=subprocess.PIPE).stdout


@dataclass
class Changes:
    """A diff between trees, which may include a temporary working-tree snapshot."""
    base: str
    paths: tuple
    worktree: bool
    end: str
    env: dict | None = None
    edits: dict = field(default_factory=dict, init=False)

    def lines(self, path):
        if path not in self.edits:
            diff = git('diff', '--no-ext-diff', '--no-textconv', '-U0', '--no-color', self.base, self.end,
                       '--', path, env=self.env)
            self.edits[path] = [line[1:] for line in diff.splitlines()
                                if line[:1] in '+-' and not line.startswith(('+++', '---'))]
        return self.edits[path]


def changes(base, *, worktree, end, env=None):
    paths = git('diff', '--name-only', '--no-renames', '-z', base, end, env=env).split('\0')
    return Changes(base, tuple(sorted(filter(None, paths))), worktree, end, env)


def matches(changed):
    """Each route that applies, with the paths that make it apply, in table order."""
    found = []
    for route in ROUTES:
        hits = []
        for path in changed.paths:
            m = re.match(route.paths, path)
            if m and (route.lines is None or any(re.match(route.lines, line) for line in changed.lines(path))):
                hits.append(m)
        if hits:
            found.append((route, hits))
    return found


def reason(route, hits):
    more = f', +{len(hits) - 1} more' if len(hits) > 1 else ''
    return f'{route.why} ({hits[0].string}{more})'


def gate_lanes(changed, *, full=False):
    """The diff-routed and full-only lanes, with the reason for each."""
    if full:
        return {lane: ['full'] for lane in (*GATE_TRIGGERED, *FULL_ONLY)}
    lanes = {}
    for route, hits in matches(changed):
        for lane in sorted(route.gate):
            lanes.setdefault(lane, []).append(reason(route, hits))
    return lanes


def routed_cases(route, hits=None):
    """The case-name filters `route` adds for the paths `hits` it matched; without `hits`, its fixed ones. A glob's
    and a text's cases are whole names (`=NAME`): a substring would also select every longer name that contains one."""
    texts = () if hits is None else {m.expand(template) for template in route.case_text for m in hits}
    return [*(route.cases if hits is None else (m.expand(template) for template in route.cases for m in hits)),
            *('=' + path.parent.name for pattern in route.case_globs
              for path in (ROOT / 'tests/cases').glob(pattern) if path.is_file()),
            *(cases_holding(texts) if texts else ())]


def cases_holding(texts):
    """The cases whose snapshot (an expected*.txt) holds one of `texts`, as whole names: about 40 ms to read them all."""
    return ['=' + path.parent.name for path in (ROOT / 'tests/cases').glob('*/*/expected*.txt')
            for snapshot in (path.read_text(errors='replace'),) if any(text in snapshot for text in texts)]


def main_cases(changed, *, full=False):
    """The case-name filters main's lane of a case mode adds: the routed cases of each route that leaves that
    mode to main (its `hand`), keyed by the mode; with `full`, every such route's, whatever changed."""
    modes = {}
    for route, hits in ([(route, None) for route in ROUTES] if full else matches(changed)):
        for mode in route.hand & ROUTED_MODES:
            modes.setdefault(mode, set()).update(routed_cases(route, hits))
    return {mode: sorted(names) for mode, names in modes.items()}


def python_suites(changed, *, full=False):
    """The routes' Python unit-test folders, each with why; with `full`, every one."""
    if full:
        return {folder: ['full'] for route in ROUTES for folder in route.python}
    suites = {}
    for route, hits in matches(changed):
        for folder in route.python:
            suites.setdefault(folder, []).append(reason(route, hits))
    return suites


# ── fast ─────────────────────────────────────────────────────────────────────────────

@dataclass
class Step:
    name: str
    why: str
    argv: list | None = None
    run: object = None  # in-process check: returns (ok, summary line)
    cwd: Path = ROOT
    passing: tuple = (0,)  # the exit statuses that pass
    prepare: object = None
    validate: object = None
    after: tuple = ()  # the steps that must pass before this one starts, where the plan has them
    env: dict | None = None  # added to the environment
    threaded: bool = False


# The steps that run the compiler or the case runner `build` installs: they start once `build` passed.
# Every other step starts at once, beside `build`, a `zig build` step too (docs, difftest, probes, cases):
# Zig's cache builds an artifact two of them need once, and the install replaces a file whole.
AFTER_BUILD = frozenset({'std-check', 'api', 'core', 'cli-smoke', 'c-table-parity', 'value-fuzz',
                         'seam-fixtures', *SUPPLEMENTAL, *TARGETS})


def routable_probe(name):
    """A live probe that isn't opt-in: an opt-in probe runs only when named by hand. `name` is a
    probe's directory under tests/probes, or one of its variants, as `warm-object-cache-system`."""
    script = ROOT / 'tests/probes' / name / 'probe.sh'
    while not script.is_file():
        if '-' not in name:
            return False
        name = name.rsplit('-', 1)[0]
        script = ROOT / 'tests/probes' / name / 'probe.sh'
    with script.open() as source:
        for line in source:
            line = line.strip()
            if line.startswith('# opt-in:'):
                return False
            if line and not line.startswith('#'):
                return True
    return True


def darwin_case(path):
    # Keep checks and expected build refusals on Linux even without a Mac.
    import case_program
    import case_snapshot
    for file in ('tests.txt', 'runs.txt'):
        for line in case_program.lines(path / file):
            if '--target=macos-arm64' not in line:
                continue
            if file == 'runs.txt':
                return True
            if 'build' not in case_program.words(line):
                continue
            sections = case_snapshot.sections((path / 'expected.txt').read_bytes())
            if not any(section.startswith(f'\ntest: {line}\n'.encode()) and
                       re.search(rb'\nexit: [1-9]\d*\s*$', section) for section in sections):
                return True
    return False


def fast_compiler(modules, cases):
    # Estimate routing.run_tests before we have a compiler to list tests. Missing
    # module tests mean a whole-package run. Never narrow the actual selection.
    counts = [len(list((ROOT / 'compiler' / module).glob('*.test.kova'))) for module in modules or ()]
    if modules is None or 0 in counts:
        return 'release', 'whole package tests'
    # The 11 CPU-s build premium paid off at 18 files but not 11. Case
    # passes are cheaper; don't count a check-only sample as a suite of builds.
    files = sum(counts)
    file_limit, case_limit = 16, 64
    mode = 'release' if files >= file_limit or cases >= case_limit else 'development'
    return mode, (f'planned test files: {files}, case passes: {cases} '
                  f'(release at {file_limit} files or {case_limit} passes)')


def fast_plan(changed, *, filters=(), only=None, scratch=Path('<scratch>'), snapshot_checks=False, update=False,
              cold=False, receipt_drivers=(), development=False, compiler_mode=None, no_darwin=None):
    """The steps `fast` runs for `changed`, and the routes behind them; `cold` runs compiler/'s tests without the
    pass cache."""
    routes = matches(changed)
    cases, touched, probes, extra, hand = list(filters), set(), [], {}, {}
    local_drivers = set()
    for route, hits in routes:
        local_drivers.update(route.drivers)
        if route.why == 'receipt driver':
            local_drivers.update(m[1] for m in hits if (ROOT / m[0] / 'receipt.toml').is_file())
            continue
        if route.why == 'case':
            # A case removed whole has nothing left to run; one whose directory is left, its snapshot gone, is still
            # selected, and the runner fails on a name that selects nothing.
            live = [m for m in hits if (ROOT / m[0]).is_dir() or m[1] in case_paths(ROOT)]
            touched.update(routed_cases(route, live))
        else:
            cases.extend(routed_cases(route, hits))
        for template in route.probes:
            probes += [m.expand(template) for m in hits]
        for check in route.fast:
            extra.setdefault(check, reason(route, hits))
        for check in route.hand:  # in the plan with --only of its step
            (extra if only == check.split()[0] else hand).setdefault(check, reason(route, hits))
    routed_filters = [c for c in cases if c]
    cases = sorted(set(filters) if update else set(routed_filters) | {'=' + name for name in touched})
    probes = sorted(p for p in set(probes) if routable_probe(p)) if only in (None, 'probes') else []
    heavy = queued('test')
    steps = []
    dev = str(scratch / 'bootstrap/dev/bin/kova') if development else None
    native = dev or 'zig-out/bin/kova'
    python_check = development and X86_LINUX

    def zig_build(*targets):
        # Through the per-user store of installs: a checkout with the same Zig build inputs reuses one built before.
        return [sys.executable, '-B', SHARED_BUILD, *heavy, 'zig', 'build', *targets, VERIFY, '--summary', 'line']
    # In HAND's order: a route's checks are a set. A case mode this machine's lane lacks can't run here at all.
    lacks = {mode: HOST_PASSES['cases'].target for mode in SUPPLEMENTAL if HOST_PASSES and mode not in HOST_PASSES}
    notes = list(dict.fromkeys(
        f'not run: {what}: {where}; ' + (f"{lacks[step]}'s lane has no such pass" if step in lacks
                                         else f'--only {step} runs {here} here')
        for check, (what, where, step, here) in HAND.items()
        if check in hand and only is None and not (check in RUN_WHOLE and check in extra)))

    if only is None and ('compiler-tests' in extra or 'tools/selfhost/cases-ratchet.tsv' in changed.paths):
        notes.append("not run: broad compiler checks: main's compiler-package lane runs the command comparison and "
                     'inventory sweep and all package tests; use --only command-ratchet or --only compiler-tests')
        if 'compiler-receipts' not in extra:
            notes.append("not run: full receipt suite: main's compiler-package lane runs all receipts; "
                         '--only compiler-receipts runs the routed drivers here')
    wants_ratchet = only == 'command-ratchet'
    auto_candidate = wants_ratchet and not os.environ.get('KOVA_COMMAND_CANDIDATE')
    qualification = command_qualification() if wants_ratchet else None
    if auto_candidate and dev and X86_LINUX:
        qualification = qualification or batch.DEFAULT_COMMAND_MODE
    elif qualification:
        raise ValueError('KOVA_COMMAND_QUALIFY requires the Linux x86-64 development compiler and automatic candidate')
    needs_pair = wants_ratchet and qualification != 'baseline-python'

    def selected(name):
        return only == name or (only is None and name in extra)

    def add(name, why, argv=None, run=None, cwd=ROOT, passing=(0,), prepare=None, validate=None, env=None, after=(), threaded=False):
        # Prerequisites are planned from the selected checks below.
        if (only in (None, name) or name in ('build', 'release-build', 'compiler-build')
                or (only == 'cases' and not update and name == 'selfhost-units')
                or (only == 'selfhost' and name in ('selfhost-units', 'compiler-tests'))):
            # A host pass runs the installed runner.
            if name in AFTER_BUILD or name in HOST_PASSES or (dev and name in ('cases', 'probes')):
                after = ('build', *after)
            steps.append(Step(name, why, argv, run, cwd, passing, prepare, validate, after=after, env=env, threaded=threaded))

    def host_pass(name, why, case_pass, where, names, report, *flags, prepare=None):
        """The step `name`: `case_pass` of this machine's lane over `names` in `where`, judged by its ratchet."""
        add(name, why, [*queued('cases'), 'zig-out/bin/cases', native, str(where), *case_pass.flags, *flags,
                        f'--jobs={CASE_JOBS}', f'--report={report}'],
            passing=(0, 1, 125), prepare=prepare,  # a failed or declined case is its ratchet's to judge
            validate=partial(target_verdict, case_pass.ratchet, report, update and recordable(case_pass.ratchet, False),
                             names, (), qemu=False))

    if snapshot_checks and changed.paths:
        # The changed files; main's python-tests lane scans every file. A change to the rules scans every file here too.
        n = len(changed.paths)
        if 'tools/private_refs.py' in changed.paths or n > PRIVATE_REFS_PATHS:
            why, paths = 'all files in the snapshot', []
        else:
            why, paths = f'{n} changed file{"s" * (n != 1)}', ['--', *changed.paths]
        add('private-refs', why, [sys.executable, '-B', str(ROOT / 'tools/private_refs.py'), '--strict', *paths])
    if snapshot_checks and only in (None, 'zig-fmt'):
        paths = None if only else changed.paths
        if zig_files := snapshot_zig_files(paths):
            scope = 'all' if only else 'changed'
            add('zig-fmt', f'{scope} Zig files in the snapshot outside vendor/', zig_fmt_command(zig_files))
    for name, lint in LINTS.items():
        read = [path for path in changed.paths if LINT_PATHS[name].match(path)
                and (not lint.each or (ROOT / path).is_file())]
        if read or (only == name and not lint.each):
            more = f', +{len(read) - 1} more' if len(read) > 1 else ''
            add(name, f'reads {read[0]}{more}' if read else f'--only={name}', lint_command(name, read))
    if 'probe-c' in extra or only == 'probe-c':
        add('probe-c', extra.get('probe-c', '--only=probe-c'),
            [sys.executable, '-B', str(ROOT / 'tests/probes/compile_c.py')], passing=(0, 125))
    if ('heavy-queue' in extra or only == 'heavy-queue') and X86_LINUX:
        add('heavy-queue', extra.get('heavy-queue', '--only=heavy-queue'),
            [sys.executable, '-B', str(ROOT / 'tools/gate/check_heavy.py')])
    if 'runtime-conformance' in extra or only == 'runtime-conformance':
        # This machine's alone; by hand the other targets too (HAND).
        targets = ['host', *(['aarch64-linux-musl', 'aarch64-macos'] if only == 'runtime-conformance' else [])]
        add('runtime-conformance', extra.get('runtime-conformance', '--only=runtime-conformance'),
            [sys.executable, '-B', str(ROOT / 'tools/runtime_conformance.py'), *targets])
    picked_units = unit_filters(changed.paths) if 'units' in extra or only == 'units' else None
    if only == 'units' and picked_units is None:
        picked_units = []
    if picked_units is not None:
        why = extra.get('units', '--only=units') + (f': tests named {", ".join(picked_units)}' if picked_units else '')
        add('units', why, [*heavy, 'zig', 'build', 'test-units', VERIFY, *(f'-Dunit-filter={f}' for f in picked_units),
                           '--summary', 'line'],
            validate=lambda picked: [error] if (error := build_verdict(picked, units=True)) else [])
    # kova check: the changed and routed cases; after a change to the case runner, or with --only check, a sample of
    # every subject too.
    sample_check = only == 'check' or (only is None and 'check sample' in extra)
    check_names = set()
    if 'check' in extra and only is None:
        paths = case_paths(ROOT)
        check_names = (touched | select(paths, routed_filters)) & paths.keys()
    wants_check = bool(check_names) or sample_check
    zig_check = wants_check and not python_check
    wants_docs = 'docs' in extra or only == 'docs'
    wants_cli = selected('cli-smoke')
    wants_fuzz = selected('value-fuzz')
    wants_std = 'std-check' in extra and only in (None, 'std-check')
    core_change = any(re.match(CORE_SOURCE, path) for path in changed.paths)
    core_sections = routed_sections(changed.paths, shared_change=core_change) if only in (None, 'core') else ()
    suites = {PYTHON_ONLY[only]: [f'--only={only}']} if only in PYTHON_ONLY else python_suites(changed)
    zig_edit = any(path.endswith('.zig') or path == 'build.zig.zon'
                   or (path.startswith('src/') and not path.endswith('.md')) for path in changed.paths)
    # A Zig change alone needs just the integrations, not both entire Python suites.
    if zig_edit and only is None:
        for folder in ZIG_INTEGRATIONS:
            suites.setdefault(folder, [])
    selfhost_units = suites.pop('tools/selfhost', [])
    if selfhost_units or only == 'selfhost':
        add('selfhost-units', (selfhost_units or ['--only=selfhost'])[0],
            batch.UNITTESTS, cwd=ROOT / 'tools/selfhost')
    if not X86_LINUX:
        wanted = (('core', 'core', core_sections), ('cli-smoke', 'cli-smoke', wants_cli),
                  ('heavy-queue', 'heavy-queue', 'heavy-queue' in extra or only == 'heavy-queue'),
                  ('probes', 'probes', probes),
                  (', '.join('py-' + Path(folder).name for folder in suites), 'python', suites))
        notes += [f'not run: {names}: {X86_LINUX_STEPS[key]}; main checks it' for names, key, on in wanted if on]
        core_sections, wants_cli, suites = (), False, {}
    for folder, whys in suites.items():
        env = {HEAVY_QUEUE_TEST: 'routed'}
        argv = batch.UNITTESTS
        if not whys:
            checks, tests = ZIG_INTEGRATIONS[folder]
            why = f'Zig edit: {checks}'
            argv = [sys.executable, '-B', '-m', 'unittest', *tests]
        else:
            why = whys[0]
            if folder in ZIG_INTEGRATIONS and not zig_edit:
                # The arm64 table also covers Zig edits but no longer needs Zig.
                skipped = 'C ABI tables' if folder == 'tools' else 'zig fmt'
                why += f'; skip {skipped} (no Zig edit; main runs it)'
        if folder in ZIG_INTEGRATIONS:
            env['KOVA_TEST_ZIG'] = 'run' if zig_edit else 'skip'
        add('py-' + Path(folder).name, why, argv, cwd=ROOT / folder, env=env)
    supplemental = [mode for mode in SUPPLEMENTAL if (only is None and mode in extra) or only == mode]
    if HOST_PASSES and (lacking := [mode for mode in supplemental if mode not in HOST_PASSES]):
        notes.append(f'not run: {", ".join(lacking)}: {HOST_PASSES["cases"].target}\'s lane has no such pass; '
                     'main runs it on x86-64 Linux')
        supplemental = [mode for mode in supplemental if mode in HOST_PASSES]
    scoped_paths = {}
    if cases and supplemental:
        paths = case_paths(ROOT)
        scoped_paths = {name: paths[name] for name in (touched | select(paths, routed_filters)) & paths.keys()
                        if not diagnostic_only(paths[name])}
    # Each target lane that runs: its cases' names, or None for every case.
    targets = {}
    for target in TARGETS:
        if only not in (None, target):
            continue
        paths = case_paths(ROOT)
        if update and filters:
            targets[target] = sorted(select(paths, filters))
        elif update or f'{target} corpus' in extra:
            targets[target] = None
        elif target in extra or only == target:
            ratchet = read_ratchet(target).passing & paths.keys()
            picked = target_sample(ratchet, paths, TARGET_SAMPLE_PER_SUBJECT)
            targets[target] = sorted((picked | touched | select(paths, routed_filters)) & paths.keys())
        elif f'{target} cases' in extra:
            targets[target] = sorted((touched | select(paths, filters)) & paths.keys())
    targets = {target: names for target, names in targets.items() if names != []}
    ordinary_cases = cases and only in (None, 'cases')
    # The reference provides headers, fixtures and the recording compiler. Development commands
    # use the self-built compiler where supported, never the recording compiler as a fallback.
    if only is None and local_drivers and 'compiler-receipts' not in extra:
        receipt_drivers = sorted(local_drivers)
        extra['compiler-receipts'] = 'routed drivers: ' + ', '.join(receipt_drivers)
    receipts = selected('compiler-receipts')
    compare = selected('selfhost')
    package_tests = only == 'compiler-tests' or (only in (None, 'selfhost') and 'compiler-tests' in extra)
    kova_steps = package_tests or compare or receipts or auto_candidate
    reference = kova_steps and (not dev or receipts or needs_pair)
    release = reference and not any(shared_build.is_input(path) for path in changed.paths)
    c_table = selected('c-table-parity')
    seam = selected('seam-fixtures')
    cross_probes = set(probes) & {'cli-build-outputs', 'static-macho-zero-fill'}
    if dev and no_darwin and cross_probes:
        notes.append(f'not run: probes {", ".join(sorted(cross_probes))}: {no_darwin}')
        probes = sorted(set(probes) - cross_probes)
    if 'c-library-linkers' in probes:
        notes.append('not run: external Zig interoperability requires a separate zig_interop dispatch')
    probe_tools = set()
    if dev and probes:
        runner = load_probe_runner()
        expanded = runner.discover(ROOT / 'tests/probes', ','.join(probes), tier='full')
        probe_tools = runner.required_tools(expanded, runner.platform_skips(expanded))
    probe_fixture = 'kova-threads' in probe_tools
    cross_cases = set()
    case_count = len(scoped_paths) * len(supplemental)
    if dev and ordinary_cases:
        # Supplemental passes leave explicit cross builds to the ordinary pass.
        paths = case_paths(ROOT)
        selected_cases = select(paths, cases)
        cross_cases = {name for name in selected_cases if darwin_case(paths[name])}
        if no_darwin and cross_cases:
            notes.append(f'not run: cases {", ".join(sorted(cross_cases))}: {no_darwin}')
            selected_cases = set(selected_cases) - cross_cases
            ordinary_cases = bool(selected_cases)
            cases = ['=' + name for name in sorted(selected_cases)]
        case_count += len(selected_cases)
    target_compiler = str(scratch / 'bootstrap/target/bin/kova') if dev and not no_darwin else native
    case_compiler = target_compiler if cross_cases else native
    probe_compiler = target_compiler if cross_probes else native
    # Only selected actions consume the plain install. ReleaseFast has its own
    # compiler and runner; an explicit ratchet candidate still needs both here.
    health = only is None and 'build' in extra
    runner = (health or (needs_pair and not release) or zig_check or
              (not python_check and (ordinary_cases or scoped_paths or targets)))
    host_compiler = not dev and (c_table or wants_fuzz or selected('api') or wants_std)
    install = (runner or host_compiler or (reference and not release) or core_sections or wants_cli or seam)
    tools = ['install'] if install else []
    if runner:
        tools.append('cases-runner')
    if c_table and not X86_LINUX:
        tools.append('c-table-fixture')
    if tools:
        why = 'kova' + (' and the case runner' if runner else '') + ' for the checks below'
        if not install:
            why = 'standalone ' + ' and '.join(tools)
        elif health and not (ordinary_cases or targets):
            why = extra['build']
        add('build', why, zig_build(*tools))
    ratchet_argv = [sys.executable, '-B', 'tools/selfhost/cases_runner.py']
    if wants_ratchet:
        command_count = len(command_ratchet(ROOT))
        if not command_count:
            raise ValueError('empty command ratchet')
    if wants_ratchet and not auto_candidate:
        add('command-ratchet', f'{command_count} ratcheted compiler actions',
            [*ratchet_argv, 'zig-out/bin/kova', '--ratchet', '--scratch', str(scratch)],
            after=('build',))
    if c_table:
        add('c-table-parity', 'C tables, include receipts and target check against ' +
            ('reviewed vectors' if X86_LINUX else 'the native Zig fixture'),
            [*heavy, sys.executable, '-B', 'tools/selfhost/c_table_parity.py', str(scratch / 'c-table'), *([dev] if dev else [])],
            validate=partial(table_verdict, host_target()))
    if seam:
        add('seam-fixtures', extra.get('seam-fixtures', '--only=seam-fixtures'),
            [sys.executable, '-B', 'tools/selfhost/seam_corpus.py', 'zig-out/bin/kova', str(scratch / 'seam-fixtures'),
             '--only', 'scalar', 'pack-hello'])
    if 'fixture-schema' in extra or only == 'fixture-schema':
        add('fixture-schema', extra.get('fixture-schema', '--only=fixture-schema'),
            [*heavy, 'zig', 'build', 'fixture-schema-check', '--summary', 'line'])
    if 'cread-archive' in extra or only == 'cread-archive':
        add('cread-archive', extra.get('cread-archive', '--only=cread-archive'),
            [*heavy, sys.executable, '-B', 'tools/check_cread_archive.py', str(scratch)])
    modules = []
    if kova_steps:
        if release:
            prefix, compiler = RELEASE_PREFIX, 'release-build'
            # An optimised build on a miss: heavy.sh's build token. A hit copies the stored install, about a second.
            add(compiler, 'ReleaseFast kova for compiler/: no Zig build input changed',
                [sys.executable, '-B', SHARED_BUILD, '--into', str(prefix), *queued('build'),
                 *verify_switch.reference_build()])
        else:
            prefix, compiler = ROOT / 'zig-out', 'build'
        binary = str(prefix / 'bin/kova')
        package, output = COMPILER_SCRATCH / 'compiler', COMPILER_SCRATCH / 'compiler-out'
        compiler_env, tool_env = package_environment(ROOT, prefix)
        # A development build may rewrite its inputs, so it and the tests check a copy, in the same place each run:
        # the compiler's caches reuse what they compiled of unchanged modules and the passes of unchanged tests. A
        # rewrite of the copy fails the step: compiler/ stays a fixed point of its own development build.
        # Share bootstrap's candidate budget. The ratchet takes its own cases token.
        candidate = queued('candidate')
        add('compiler-build', 'development build of the formatter' if dev else 'development build of compiler/',
            [*candidate, dev or binary, 'build', f'--out-dir={output}', str(package / 'cmd/kova_format' if dev else package)],
            prepare=partial(mirror, ROOT / 'compiler', package), env=tool_env, after=(compiler,) if reference else (),
            validate=lambda _: rewritten(ROOT / 'compiler', package))
        if auto_candidate:
            assets = Path(dev).with_name('kova-runtime') if dev else prefix / 'bin/kova-runtime'
            add('command-ratchet', f'{command_count} equal checks and check crash coverage',
                [*ratchet_argv, *check_arguments(binary, dev or str(output / 'kova'), qualification, scratch)],
                after=('compiler-build',), env={
                    'KOVA_SELFHOST_STD_SOURCE': str(ROOT / 'lib/std'),
                    'KOVA_SELFHOST_STD_PREFIX': str(assets / 'std-prefix.image'),
                })
        if package_tests:
            modules = test_modules(changed.paths) if only is None else None
        if modules != []:
            flags = ['--no-cache'] if cold else []
            # The reference compiler on other hosts only accepts one path.
            argv = ([sys.executable, '-B', str(ROOT / 'tools/selfhost/routing.py'), dev, str(package),
                     *modules, *flags] if dev and modules else [dev or binary, 'test', *flags, str(package)])
            # Hosted resolver tests open the install's runtime. A already gets it from bootstrap.
            test_env = tool_env if dev else dict(tool_env, KOVA_SELFHOST_RUNTIME_BIN=str(prefix / 'bin'))
            add('compiler-tests', extra.get('compiler-tests', '--only=compiler-tests'), [*candidate, *argv],
                after=('compiler-build',), env=test_env, validate=lambda _: rewritten(ROOT / 'compiler', package))
        if compare:
            add('selfhost', extra.get('selfhost', '--only=selfhost'),
                [sys.executable, '-B', str(ROOT / 'tools/selfhost/formatter_smoke.py'),
                 '--formatter', str(output / 'kova_format'), '--scratch', str(scratch)], after=('compiler-build',))
        if receipts:
            if release and only == 'compiler-receipts' and not receipt_drivers:
                selection = receipt_selection(ROOT, changed.paths)
                if selection is not None:
                    receipt_drivers, unaffected = selection
                    notes.extend(f'compiler-receipts/{name}: not run: unaffected' for name in unaffected)
            drivers = [f'--driver={name}' for name in receipt_drivers]
            build_options, validate = [], None
            if dev:
                report = scratch / 'completed.txt'
                build_options = ['--installed-builder', dev, '--completed', str(report)]
                expected = sorted(name for name in batch.receipt_inventory(ROOT / 'compiler')
                                  if not receipt_drivers or name in receipt_drivers)
                notes.append(f'compiler-receipts: builder={dev} recorder={binary} drivers={", ".join(expected)}')
                validate = partial(receipt_verdict, package, report, expected)
            add('compiler-receipts', extra.get('compiler-receipts', '--only=compiler-receipts'),
                [*([] if SHARED_HOST else DELEGATED), sys.executable, '-B', str(ROOT / 'tools/selfhost/receipts.py'),
                 binary, str(package),
                 str(COMPILER_SCRATCH / 'receipts'), str(scratch / 'receipts'),
                 *build_options, *(['--queue'] if SHARED_HOST else []), '--fit-memory', *drivers],
                after=('compiler-build',), validate=validate,
                # Use the recording compiler's verifier policy, independently of the recorded bytes.
                env=dict(compiler_env, KOVA_SLICE_TRACE_LINES='0' if release else '1'))
    if wants_std:
        # The compiler checks all of std together, including users of changed modules.
        add('std-check', extra['std-check'],
            [*heavy, native, 'check', '--release', '--std=lib/std', 'lib/std'])
    if ordinary_cases and 'cases' in HOST_PASSES:
        host_pass('cases', 'cases: ' + ', '.join(sorted(set(cases))), HOST_PASSES['cases'], 'tests/cases',
                  sorted(select(case_paths(ROOT), cases)), scratch / 'cases.jsonl',
                  '--filter=' + ','.join(cases), *(['--update'] if update else []))
    elif ordinary_cases and python_check:
        import check_cases
        ordinary_dir = scratch / 'ordinary-cases'
        ordinary_report = scratch / 'cases.jsonl'
        paths = case_paths(ROOT)
        ordinary = {name: paths[name] for name in select(paths, cases)}
        missing = touched - paths.keys()
        flags = []
        if update:
            # The runner stages updates itself so only successful cases write back.
            ordinary_dir = ROOT / 'tests/cases'
            flags = ['--update', '--filter=' + ','.join('=' + name for name in sorted(ordinary))]

        def stage_ordinary():
            if missing:
                raise ValueError('missing case snapshot: ' + ', '.join(sorted(missing)))
            stage_cases(ordinary, ordinary_dir, sorted(ordinary))

        add('cases', 'cases: ' + ', '.join(cases),
            [*queued('cases'), sys.executable, '-B', CHECK_RUNNER, case_compiler, str(ordinary_dir),
             '--mode=ordinary', *flags, f'--jobs={CASE_JOBS}', f'--report={ordinary_report}'],
            prepare=None if update else stage_ordinary,
            validate=partial(check_cases.validate, ordinary_report, ordinary, mode='ordinary'))
    elif ordinary_cases and dev:
        add('cases', 'cases: ' + ', '.join(cases),
            [*queued('cases'), 'zig-out/bin/cases', case_compiler, 'tests/cases', '--filter=' + ','.join(cases),
             *(['--update'] if update else []), f'--jobs={CASE_JOBS}'])
    elif ordinary_cases:
        add('cases', 'cases: ' + ', '.join(sorted(set(cases))),
            [*heavy, 'zig', 'build', 'cases', VERIFY, '-Dfilter=' + ','.join(cases),
             *(['-Dupdate=true'] if update else []), f'-Djobs={CASE_JOBS}', '--summary', 'line'])
    if scoped_paths:
        scoped_dir = scratch / 'supplemental-cases'
        staging = threading.Lock()  # the modes' steps run at once and share one copy

        def stage():
            with staging:
                if not scoped_dir.exists():
                    stage_cases(scoped_paths, scoped_dir, sorted(scoped_paths))

        for mode in supplemental:
            why = extra.get(mode, f'--only={mode}') + ': ' + ', '.join(sorted(scoped_paths))
            report = scratch / (mode + '.jsonl')
            if mode in HOST_PASSES:
                host_pass(mode, why, HOST_PASSES[mode], scoped_dir, sorted(scoped_paths), report, prepare=stage)
                continue
            if python_check:
                import check_cases
                runner = [sys.executable, '-B', CHECK_RUNNER]
                validate = partial(check_cases.validate, report, scoped_paths, mode=mode)
            else:
                runner = ['zig-out/bin/cases']
                validate = partial(supplemental_verdict, mode, report, scoped_paths)
            add(mode, why, [*queued('cases'), *runner, native, str(scoped_dir),
                           f'--mode={mode}', f'--jobs={CASE_JOBS}', f'--report={report}'],
                prepare=stage, validate=validate)
    for target, names in targets.items():
        why = (extra.get(f'{target} corpus') or extra.get(target) or extra.get(f'{target} cases') or f'--only={target}') + (
            ': every case' if names is None else ': ' + (', '.join(names) or 'no case'))
        emulator = shutil.which(TARGETS[target])
        if emulator is None:
            # Never a pass: the line says the lane didn't run.
            def not_run(emulator=TARGETS[target]):
                return True, f'not run: no {emulator} on the PATH'
            add(target, why, run=not_run)
            continue
        case_count += len(names) if names is not None else len(case_paths(ROOT))
        report = scratch / (target + '.jsonl')
        where = Path('tests/cases') if names is None else scratch / (target + '-cases')

        def stage(names=names, where=where):
            if names is not None and not where.exists():
                stage_cases(case_paths(ROOT), where, names)

        runner = [sys.executable, '-B', CHECK_RUNNER] if python_check else ['zig-out/bin/cases']
        # An update probes native-only cases too: a new pass promotes the case in the ratchet.
        native_only = {}
        if python_check and not update:
            for name, why_not in read_ratchet(target).qemu.items():
                if names is None or name in names:
                    native_only[name] = f'not run: {name} (checked on native {target}): {why_not}'
        add(target, why, [*queued('cases'), *runner,
                          *(arg for name, notice in native_only.items() for arg in ('--native-only', name, notice)),
                          native, str(where), '--mode=written-static', f'--target={target}',
                          f'--jobs={CASE_JOBS}', f'--report={report}'],
            passing=(0, 1), prepare=stage, env={target_runner: TARGETS[target]},
            validate=partial(target_verdict, target, report, update, names, missing_cross_c_tools(),
                             python_runner=python_check, native_only=native_only))
    if 'api' in extra:
        def current_api():
            return check_api(Path(dev), verify_switch.runtime(ROOT, scratch / 'bootstrap/reference'))
        add('api', extra['api'], run=current_api if dev else check_api)
    if core_sections:
        llvm_oracle = ['--llvm-oracle', 'zig-out/bin/kova'] if dev else []
        add('core', 'sections: ' + ', '.join(core_sections),
            [*heavy, sys.executable, '-B', 'tools/core_check.py', native, str(scratch / 'core'),
             *llvm_oracle,
             '--sections', ','.join(core_sections), '--jobs', '3'])
    if wants_docs and dev and only in (None, 'docs'):
        add('docs', extra.get('docs', '--only=docs'),
            [*heavy, 'bash', '-ec', 'python3 -B tools/check_docs_integration.py "$1"; python3 -B tools/check_docs.py "$1"',
             'docs', dev])
    elif wants_docs:
        add('docs', extra.get('docs', '--only=docs'),
            [*heavy, 'zig', 'build', 'check-docs', VERIFY, '--summary', 'line'])
    if wants_cli:
        recorder = ['--recorder', 'zig-out/bin/kova'] if dev else []
        add('cli-smoke', extra.get('cli-smoke', '--only=cli-smoke'),
            [*heavy, sys.executable, '-B', 'tools/cli_smoke.py', native, str(scratch / 'cli-smoke'), *recorder])
    if 'difftest' in extra or only == 'difftest':
        argv = ([sys.executable, '-B', 'tools/difftest.py', dev, '--seeds=0..127',
                 f'--output={scratch / "difftest/failures"}'] if dev else
                ['zig', 'build', 'difftest', VERIFY, '-Dseeds=0..127', '--summary', 'line'])
        add('difftest', extra.get('difftest', '--only=difftest'), [*heavy, *argv],
            validate=lambda lines: [error] if (error := require(lines, DIFFTEST)) else [])
    if wants_fuzz:
        # Exit 2: only declines the decline set records.
        add('value-fuzz', extra.get('value-fuzz', '--only=value-fuzz'),
            [*heavy, sys.executable, '-B', str(ROOT / 'tools/soundness/value_fuzz.py'), 'run',
             '--seeds', FAST_VALUE_SEEDS, '-j', str(FAST_VALUE_JOBS), '--kova', dev or str(ROOT / 'zig-out/bin/kova'),
             '--out', str(scratch / 'value-fuzz')], passing=(0, 2))
    if probes and dev:
        timings = scratch / 'probes.tsv'
        add('probes', 'probes: ' + ', '.join(probes),
            [*heavy, sys.executable, '-B', 'tests/probes/run.py', f'--timings={timings}', probe_compiler,
             *([shutil.which('zig') or 'zig'] if 'zig' in probe_tools else []),
             '--filter=' + ','.join(probes), '--tier=full'], threaded=probe_fixture,
            validate=partial(probe_receipts, timings=timings, names=[p.name for p in expanded]))
    elif probes and X86_LINUX:
        add('probes', 'probes: ' + ', '.join(probes),
            [*heavy, 'zig', 'build', 'native-probes', VERIFY, '-Dfilter=' + ','.join(probes), '--summary', 'line'])
    if wants_check:
        # main's kova-check lane checks every case.
        # A sample is picked when the step starts: reading every case's sources takes about a second.
        paths = case_paths(ROOT)
        where = scratch / 'check-cases'
        report = scratch / 'check.jsonl'
        selected = {}

        def stage():
            if not where.exists():
                names = check_names
                if sample_check:
                    picked = target_sample(paths.keys(), paths, CHECK_SAMPLE_PER_SUBJECT)
                    names = (picked | touched | select(paths, routed_filters)) & paths.keys()
                selected.update((name, paths[name]) for name in names)
                stage_cases(paths, where, sorted(selected))

        scope = (': a sample of each subject, and the changed and routed cases' if sample_check
                 else ': ' + ', '.join(sorted(check_names)))
        runner = ['zig-out/bin/cases']
        validate = None
        if python_check:
            import check_cases
            runner = [sys.executable, '-B', CHECK_RUNNER]
            validate = partial(check_cases.validate, report, selected)

        add('check', (extra.get('check') or extra.get('check sample') or '--only=check') + scope,
            [*queued('cases'), *runner, native, str(where), '--mode=check',
             f'--jobs={CASE_JOBS}', f'--report={report}'], prepare=stage, validate=validate,
            after=() if python_check else ('build',))
    if only in SUPPLEMENTAL and not scoped_paths:
        notes.append('no executable cases routed; rerun this command with --filter=CASE')
    if only == 'cases' and not cases and not cross_cases:
        notes.append('no cases: none changed or routed; rerun this command with --filter=CASE')
    elif 'units' in extra and not cases and only is None:
        notes.append('no cases routed: rerun this command with --filter=CASE')
    if only == 'probes' and not probes and not cross_probes:
        notes.append('no native probes routed: no remaining probe has changed files')
    if only == 'core' and not core_sections:
        notes.append('no core sections routed by changed paths')
    if only == 'std-check' and 'std-check' not in extra:
        notes.append('no changed standard library sources to check')
    if dev and needs_bootstrap(steps):
        # Receipt drivers use the reference compiler, so only count work done by A.
        if compiler_mode:
            mode_reason = '--compiler-mode'
        elif auto_candidate:
            compiler_mode, mode_reason = 'release', 'command comparison and whole-corpus crash checks'
        else:
            compiler_mode, mode_reason = fast_compiler(modules, case_count)
        notes.append(f'{compiler_mode} compiler: {mode_reason}')
    return routes, steps, notes, compiler_mode


def command_qualification():
    qualification = os.environ.get('KOVA_COMMAND_QUALIFY')
    if qualification not in (None, 'live-python', 'baseline-runner', 'baseline-python'):
        raise ValueError(f'unknown KOVA_COMMAND_QUALIFY: {qualification}')
    return qualification


def check_arguments(reference, candidate, qualification, scratch):
    args = [reference, candidate] if qualification in (None, 'live-python') else [candidate]
    if qualification != 'baseline-python':
        args.extend(['--runner', str(Path(reference).with_name('cases'))])
    if qualification:
        args.append(f'--qualify={qualification}')
    return [*args, '--candidate-commands=check', '--ratchet', '--no-crash', '--scratch', str(scratch)]


def package_environment(root, prefix):
    compiler_env = cread.compiler_env(root, host_target(), prefix, os.environ)
    if X86_LINUX:  # The bootstrap already verified the entry. Don't repair it mid-run.
        compiler_env['GIT_ALLOW_PROTOCOL'] = 'none'
    return compiler_env, cread.tool_env(compiler_env)


def mirror(source, target):
    """Make `target` a copy of `source`, keeping the kova-out folder `target` has and the files' times."""
    if target.exists():
        for entry in target.iterdir():
            if entry.name != 'kova-out':
                shutil.rmtree(entry) if entry.is_dir() and not entry.is_symlink() else entry.unlink()
    shutil.copytree(source, target, symlinks=True, ignore=shutil.ignore_patterns('kova-out'), dirs_exist_ok=True)


def rewritten(source, target):
    """A failure naming the sources a development build rewrote in `target`, a mirror of `source`: committed code
    the formatter would change, which every development build of the checkout rewrites in place."""
    def files(root):
        return {p.relative_to(root) for p in root.rglob('*') if 'kova-out' not in p.relative_to(root).parts and p.is_file()}

    before, after = files(source), files(target)
    changed = {p for p in before & after if (source / p).read_bytes() != (target / p).read_bytes()}
    names = sorted(map(str, changed | (before ^ after)))
    if names:
        return [f'a development build rewrites {len(names)} committed file{"s" * (len(names) != 1)} '
                f'(commit what `kova check {source.name}` writes): {", ".join(names)}']
    return []


def receipt_verdict(package, report, expected, _):
    actual = report.read_text().splitlines() if report.is_file() else []
    return completed('receipt drivers', expected, actual) + rewritten(ROOT / 'compiler', package)


def queued(token):
    """A command's prefix to take a heavy.sh `token` on a shared host (SHARED_HOST); on another Linux, the delegated
    cgroup scope heavy.sh would give; else none."""
    return [HEAVY, token, '--'] if SHARED_HOST else DELEGATED


def unit_filters(paths):
    """The Zig unit tests `fast` runs for a change to `paths`, as name filters; empty: every test; None: none. A
    test's name starts with its file's path under src/ (`core.verify.test.…`), so a change to compiler source runs
    its own area's tests (`core.` for anything under src/core/), and Zig builds only the code they reach: a fifth of
    the whole test build for src/core. A change to std's sources runs the tests that read them as data (its file
    list, C and reach, its public names, its docs). A change to the runtime runs none: its own suite is the
    runtime-conformance step. The tests of other areas that reach the change through the compiler are main's
    debug-units lane's, which runs every test on every run; a change elsewhere (vendor/, the build script) or to an
    area without tests of its own runs every test."""
    filters = None
    for path in paths:
        if not any('units' in route.fast and re.match(route.paths, path) for route in ROUTES) or (
                path.startswith('lib/runtime/')):
            continue
        filters = filters or set()
        if path.startswith('lib/std/'):
            filters.update(STD_UNIT_TESTS)
            continue
        area = re.match(r'src/(\w+)(?:/|\.zig$)', path)
        if area is None:
            return []
        name = area[1]
        if name == 'thread_owner':
            # The ownership/allocator integration is now an arena test.
            name = 'scratch_arena'
        if not has_unit_tests(name):
            return []
        filters.add(name + '.')
        filters.update(tests for seam, tests in SEAM_TESTS if re.match(seam, path))
    return None if filters is None else sorted(filters)


def has_unit_tests(area):
    sources = [ROOT / 'src' / f'{area}.zig', *(ROOT / 'src' / area).rglob('*.zig')]
    return any(re.search(r'^\s*test\b', path.read_text(errors='replace'), re.M) for path in sources if path.is_file())


def snapshot_zig_files(paths):
    """The regular Zig files `fast` snapshots (tracked or new, not ignored) outside vendor/, as `main` checks."""
    if paths is not None and not any(path.endswith('.zig') for path in paths):
        return []
    listed = git('ls-files', '-z', '--cached', '--others', '--exclude-standard', '--', '*.zig', ':(exclude)vendor/**')
    files = set(listed.split('\0'))
    if paths is not None:
        files.intersection_update(paths)
    return sorted(path for path in files
                  if path and (ROOT / path).is_file() and not (ROOT / path).is_symlink())


def zig_fmt_command(paths):
    return ['zig', 'fmt', '--check', *('./' + path for path in paths)]


def supplemental_verdict(mode, report, paths, lines):
    try:
        rows = case_rows(report, paths)
    except (OSError, ValueError) as exc:
        return [str(exc)]
    return case_verdict(lines, mode, len(paths)) + check_rows(rows, mode, target_skips(lines))


def target_verdict(target, report, record, names, missing, lines, qemu=True, python_runner=False, native_only=()):
    """A target lane's verdict, under qemu-user (else on the target's machine, `qemu` false), against its ratchet
    (target_cases.py) over the cases it ran, `names` (None: every case); with `record`, its new passes are written
    down. `missing`: the tools to build a program with C for the target this host lacks; a case refused for one is
    not run, and says so. The judgement's lines go to the step's log; its failures fail the step."""
    if not report.is_file():
        return [f'{target}: the case runner wrote no report']
    if python_runner:
        import check_cases
        paths = case_paths(ROOT)
        selected = paths if names is None else {name: paths[name] for name in names}
        if errors := check_cases.validate(report, selected, lines, 'written-static', target, native_only=native_only):
            return errors
        for name in native_only:
            print('  ' + native_only[name], flush=True)
    judged = io.StringIO()
    failed = target_check(target, report, qemu=qemu, record=record, scope=names, missing=missing, out=judged)
    lines = judged.getvalue().splitlines()
    if record:
        print(judged.getvalue(), end='', flush=True)
    else:
        print(''.join(f'  {line}\n' for line in lines if line.startswith('not run: ')), end='', flush=True)
    return [line for line in lines if failed and line.startswith('FAIL')] or (['FAIL ' + lines[0]] if failed else [])


def check_api(kova=None, env=None):
    kova = kova or ROOT / 'zig-out/bin/kova'
    ran = subprocess.run([kova, 'doc', '--list'], cwd=ROOT / 'lib/std', text=True,
                         env=os.environ | env if env else None,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if ran.returncode == 0 and ran.stdout == (ROOT / 'lib/std/API.txt').read_text():
        return True, 'API.txt: current'
    return False, ('API.txt: stale; from the repository root: '
                   '(cd lib/std && ../../zig-out/bin/kova doc --list > API.txt)')


def print_changes(title, changed, routes):
    print(f'{title}: {len(changed.paths)} changed path(s) since {changed.base[:12]}')
    for path in changed.paths[:12]:
        print(f'  {path}')
    if len(changed.paths) > 12:
        print(f'  ... +{len(changed.paths) - 12} more')
    for route, hits in routes:
        print(f'  route: {reason(route, hits)}')


def headline(title, changed, routes, target):
    """One line: base to target, how many paths changed, and the routes they matched."""
    n = len(changed.paths)
    names = ', '.join(route.why for route, _ in routes) or 'no routes'
    return f'{title}  {changed.base[:12]}→{target} ({n} file{"s" * (n != 1)}: {names})'


def target(changed):
    """HEAD, or `worktree` where `changed` includes uncommitted edits."""
    if changed.worktree and changed.end != git('rev-parse', 'HEAD^{tree}').strip():
        return 'worktree'
    return git('rev-parse', '--short=12', 'HEAD').strip()


def show(argv):
    return shlex.join(map(str, argv)).replace(HEAVY, '$H')


def short(step):
    """A step's command without what every step shares: heavy.sh, the verify flag, the summary."""
    if step.run:
        return f'in-process {step.run.__name__}'
    if step.argv == batch.UNITTESTS:
        return f'unittest in {step.cwd.relative_to(ROOT)}'
    if step.argv[:3] == [sys.executable, '-B', SHARED_BUILD]:  # the build the store runs on a miss
        return short(replace(step, argv=step.argv[5 if step.argv[3] == '--into' else 3:]))
    if step.argv[0] == sys.executable:
        script = str((ROOT / step.argv[2]).relative_to(ROOT))  # absolute or relative to the checkout
        if '--' in step.argv:  # a check of the changed files: the reason names them
            return shlex.join([script, *step.argv[3:step.argv.index('--')]])
        return shlex.join([script, *step.argv[3:]])
    if step.argv[:3] == zig_fmt_command([]):
        return f'zig fmt --check ({len(step.argv) - 3} files)'
    argv = [str(a) for a in step.argv if a != VERIFY]
    argv = argv[3:] if argv[0] == HEAVY else argv
    if argv[0] == sys.executable:
        argv = [str(Path(a).relative_to(ROOT)) if a.startswith(f'{ROOT}/') else a for a in argv[2:]]
    return shlex.join(argv).replace(' --summary line', '')


def tally(lines):
    """A step's summary lines in a few words: what passed of what ran; None if they don't say."""
    text = '\n'.join(lines)
    for pattern, render in (
            (r'\S+ outcomes: (\d+) passed, (\d+) not yet, (\d+) failed',
             lambda m: f'{m[1]} passed, {m[2]} not yet, {m[3]} known wrong' if m[3] != '0' else f'{m[1]} passed, {m[2]} not yet'),
            (r'cases: (\d+)(?: of \d+)? cases?\b.*?, (\d+) failed', lambda m: f'{int(m[1]) - int(m[2])}/{m[1]}'),
            (UNITS, lambda m: f'{m[1]}/{m[2]}' + (f', {m[3]} skipped' if m[3] else '')),
            (r'difftest: (\d+) seeds', lambda m: f'{m[1]} seeds'),
            (r'value-fuzz: generator \S+, seeds \S+: (\d+) programs, (\d+) passed, (\d+) declined',
             lambda m: f'{m[2]} passed, {m[3]} known declines of {m[1]}'),
            # The docs step also runs Python fixtures; keep its corpus block count.
            (r'check_docs: \d+ files, (\d+) blocks checked, 0 failed', lambda m: f'{m[1]} blocks'),
            (r'Ran (\d+) tests? in', lambda m: f'{m[1]} tests'),
            (r'shared build: (hit|miss)', lambda m: f'shared {m[1]}')):
        if m := re.search(pattern, text):
            return render(m)
    return None


class Commands:
    """The commands a `fast` run has started, each in a process group of its own, so that a red step
    or an interrupt stops the rest."""

    def __init__(self):
        self.lock = threading.Lock()
        self.running = set()
        self.stopped = False

    def call(self, argv, **options):
        """`argv`'s exit status and the CPU time it and the descendants it waited for took; None
        if the run has stopped."""
        with self.lock:
            if self.stopped:
                return None
            child = subprocess.Popen(argv, start_new_session=True, **options)
            self.running.add(child)
        try:
            _, status, usage = os.wait4(child.pid, 0)
        finally:
            with self.lock:
                self.running.discard(child)
        child.returncode = os.waitstatus_to_exitcode(status)
        return child.returncode, usage.ru_utime + usage.ru_stime

    def stop(self):
        with self.lock:
            self.stopped = True
            for child in self.running:
                signal_group(child.pid, signal.SIGTERM)


@dataclass
class Row:
    name: str
    ok: bool
    seconds: float
    summary: str
    count: str | None
    cpu: float = 0.0
    rc: int | None = None
    runner: tuple[Path, str] | None = None


def run_step(step, commands, scratch, title, verbose, index_env):
    """One step to its row; None if the run had stopped before it started."""
    begun = time.monotonic()
    log = scratch / f'{step.name}.log'
    if step.prepare:
        step.prepare()
    if step.run:
        if commands.stopped:
            return None
        ok, summary = step.run()
        log.write_text(summary + '\n')
        return Row(step.name, ok, time.monotonic() - begun, summary,
                   summary if summary.startswith('not run') else None)
    if verbose:
        print(f'{title}: {step.name}: {show(step.argv)}', flush=True)
    runner = next(((ROOT / arg, verify_switch.digest(ROOT / arg)) for arg in step.argv
                   if str(arg).endswith('/bin/cases') or arg == CHECK_RUNNER), None)
    env = index_env if step.name == 'private-refs' else os.environ | (step.env or {})
    if step.argv[:3] == [sys.executable, '-B', SHARED_BUILD]:
        env = verify_switch.zig_environment(env)
    direct = ('zig', 'build') in zip(step.argv, step.argv[1:])
    stage = zig_reference.checkout(ROOT) if direct and SHARED_BUILD not in step.argv else nullcontext(step.cwd)
    with log.open('w') as out, stage as cwd:
        ran = commands.call(step.argv, cwd=cwd, stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT, env=env)
    if ran is None:
        return None
    rc, cpu = ran
    lines = log.read_text(errors='replace').splitlines()
    picked = [line.strip() for line in lines if SUMMARY.match(line)]
    # The checker's own verdict, else zig's build summary, else the last line.
    summary = ([p for p in picked if not p.startswith('Build Summary:')] or picked or lines or [''])[-1].strip()
    ok = rc in step.passing
    if not ok:
        summary = f'exit {rc}: {summary}'
    elif step.validate and (errors := step.validate(picked)):
        ok, summary = False, errors[0]
        with log.open('a') as out:
            out.write('\n'.join(errors) + '\n')
    count = tally(picked)
    if step.name == 'probe-c' and rc == 125:
        ok = summary.startswith('not run: probe-c:')
        count = summary
    return Row(step.name, ok, time.monotonic() - begun, summary, count, cpu, rc, runner)


def usage():
    # Children include waited-for descendants, even through wait4. Summing
    # command rows instead misses bootstrap and in-process checks.
    own = resource.getrusage(resource.RUSAGE_SELF)
    children = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu = own.ru_utime + own.ru_stime + children.ru_utime + children.ru_stime
    return cpu, max(own.ru_maxrss, children.ru_maxrss) / (2**20 if sys.platform == 'darwin' else 1024)


def queue_seconds(path):
    """Time with at least one command waiting for host admission, even in parallel."""
    if not path.exists():
        return 0.0
    waiting = 0
    last = total = 0.0
    for stamp, delta in sorted(tuple(map(float, line.split())) for line in path.read_text().splitlines()):
        if waiting > 0:
            total += stamp - last
        waiting += delta
        last = stamp
    # A failing sibling can stop a waiter before admission. heavy.sh timestamps
    # events with Linux /proc/uptime, which includes time spent suspended.
    if waiting:
        total += time.clock_gettime(time.CLOCK_BOOTTIME) - last
    return total


def cost(start, scratch):
    started, initial_cpu = start
    cpu, rss = usage()
    return (f'{time.monotonic() - started:.1f}s (cpu {cpu - initial_cpu:.1f}s, peak RSS {rss:.0f} MiB, '
            f'queue {queue_seconds(scratch / "queue.log"):.2f}s)')


def needs_bootstrap(steps):
    return X86_LINUX and any(step.name in NATIVE_STEPS for step in steps)


def run_steps(title, changed, routes, steps, notes, scratch, *, start, source, verbose, index_env, update,
              compiler_mode, darwin=None):
    """Each step as soon as the steps it comes after have passed, the others alongside; the first red
    stops the rest, which count as not run."""
    if verbose:
        print_changes(title, changed, routes)
        if not steps:
            print(f'{title}: nothing to check')
    else:
        print(headline(title, changed, routes, target(changed)), flush=True)
    queue_log = scratch / 'queue.log'
    bootstrap = needs_bootstrap(steps)
    if bootstrap:
        out = scratch / 'bootstrap'
        head = commit('HEAD')
        identity = head if git('rev-parse', head + '^{tree}').strip() == source else f'tree:{source} (HEAD={head})'
        before = time.monotonic()
        threaded = any(step.threaded for step in steps)
        binary, env = verify_switch.bootstrap(ROOT, out, identity, mode='fast', queue_log=queue_log,
                                              compiler_mode=compiler_mode, threaded=threaded)
        bootstrap_seconds = time.monotonic() - before
        expected = verify_switch.digest(binary)
        assets = verify_switch.assets(binary)
        if threaded:
            fixture_digest = verify_switch.threaded_digest(binary)
            notes.append(f'threaded compiler: kova-threads sha256={fixture_digest} source={identity}')

        def check_runtime():
            if (not binary.with_name('kova-runtime').samefile(out / 'reference/bin/kova-runtime')
                    or assets != verify_switch.assets(binary) or env != verify_switch.runtime(ROOT, out / 'reference')):
                raise ValueError('bootstrap runtime mismatch')

        check_runtime()
        target_binary = out / 'target/bin/kova'
        cross = [step for step in steps if str(target_binary) in (step.argv or ())]
        target_digest = None
        if cross:
            # A prefers its sibling runtime to environment overrides. Give that
            # executable a second path for the complete target and probe install.
            target_binary.parent.mkdir(parents=True)
            target_binary.hardlink_to(binary)
            if any(step.threaded for step in cross):
                target_binary.with_name('kova-threads').hardlink_to(binary.with_name('kova-threads'))
            target_env = verify_switch.cross_install(ROOT, out / 'reference', out / 'target', darwin)
            target_digest = verify_switch.assets(target_binary)
            notes.append(f'target runtime={target_env["KOVA_SELFHOST_RUNTIME_ID"]} assets={target_digest}')
        if worktree_tree(scratch)[0] != source:
            raise ValueError('source changed during compiler bootstrap')
        # Don't expose stale fixtures from another selection in either install.
        build = next((step.argv for step in steps if step.name == 'build'), ())
        for tool in ('cases-runner', 'c-table-fixture'):
            if tool in build:
                name = 'cases' if tool == 'cases-runner' else tool
                for compiler in ([binary, target_binary] if cross else [binary]):
                    compiler.with_name(name).symlink_to(ROOT / 'zig-out/bin' / name)
        for step in steps:
            if step.name in NATIVE_STEPS or step.name == 'command-ratchet':
                step.env = (step.env or {}) | (target_env if step in cross else env)
                if step.name == 'probes':
                    step.env.update(KOVA_PROBE_RELEASE=str(target_binary if step in cross else binary), KOVA_PROBE_ZIG_SHA256='',
                                    KOVA_PROBE_COMPILER=expected, KOVA_PROBE_THREADS=fixture_digest if threaded else '')
        notes.append((out / 'builder.txt').read_text().strip())
        notes.append((out / 'compiler.txt').read_text().strip() + f' runtime={env["KOVA_SELFHOST_RUNTIME_ID"]} assets={assets}')
    if SHARED_HOST:
        for step in steps:
            step.env = (step.env or {}) | {'KOVA_SELFHOST_QUEUE_LOG': str(queue_log)}
    planned = {step.name for step in steps}
    pending, running, rows, failed = list(steps), {}, {}, None
    commands = Commands()
    with ThreadPoolExecutor(max_workers=max(len(steps), 1)) as pool:
        try:
            while pending or running:
                if failed is None:
                    for step in [s for s in pending if all(d in rows or d not in planned for d in s.after)]:
                        pending.remove(step)
                        running[pool.submit(run_step, step, commands, scratch, title, verbose, index_env)] = step
                if not running:
                    break
                done, _ = wait(running, return_when=FIRST_COMPLETED)
                for future in done:
                    step = running.pop(future)
                    row = future.result()
                    # After a red step, a step that ends red was stopped: not run.
                    if row is None or (failed is not None and not row.ok):
                        continue
                    rows[step.name] = row
                    if not row.ok:
                        failed = row
                        commands.stop()
        except BaseException:
            commands.stop()
            raise
    finished = [rows[step.name] for step in steps if step.name in rows]
    unrun = [step.name for step in steps if step.name not in rows]
    if not failed and not update and worktree_tree(scratch)[0] != source:
        raise ValueError('source changed during fast')
    if bootstrap:
        for runner, digest in sorted({row.runner for row in finished if row.runner}):
            if verify_switch.digest(runner) != digest:
                raise ValueError(f'case runner changed during fast: {runner}')
            notes.append(f'runner: {runner} sha256={digest}')
        if verify_switch.digest(binary) != expected:
            raise ValueError('compiler changed during fast')
        check_runtime()
        for step in steps:
            if step.threaded and verify_switch.threaded_digest(target_binary if step in cross else binary) != fixture_digest:
                raise ValueError('threaded compiler changed during fast')
        if target_digest and (not target_binary.samefile(binary) or verify_switch.assets(target_binary) != target_digest):
            raise ValueError('target compiler or runtime changed during fast')
    elapsed = cost(start, scratch)
    if failed:
        log = scratch / f'{failed.name}.log'
        if failed.name == 'private-refs':
            print(log.read_text(errors='replace'), end='')  # its findings, whole
        elif verbose:
            print(''.join(f'  {line}\n' for line in log.read_text(errors='replace').splitlines()[-40:]), end='')
        else:
            print(f'FAIL {failed.name}{f" (exit {failed.rc})" if failed.rc is not None else ""}  log: {log}')
            print(''.join(f'  {line}\n' for line in excerpt(log, 30, pick=None)), end='')
    parts = [f'{row.name} {row.seconds:.1f}s' + (f' ({row.count})' if row.count else '') for row in finished]
    if bootstrap:
        parts.insert(0, f'bootstrap {bootstrap_seconds:.1f}s')
    pass_line = ' · '.join([f'PASS {elapsed}', *(parts or ['nothing to check'])])
    reasons = [f'  {step.name}: {step.why}' for step in steps]
    if bootstrap:
        reasons.insert(0, f'  bootstrap: {bootstrap_seconds:.1f}s, {compiler_mode} compiler for ' + ', '.join(
            step.name for step in steps if step.name in NATIVE_STEPS))
    if failed:
        detail = [f'FAIL {elapsed} · {failed.name}', *reasons,
                  *(f'  {row.name}: {row.seconds:.1f}s {row.summary}' for row in finished),
                  *(f'  {name}: not run after {failed.name} failed' for name in unrun), *notes]
        (scratch / 'receipt.txt').write_text('\n'.join(detail) + '\n')
    if verbose:
        print(f'\n{title} receipt (base {changed.base[:12]}, head {git("rev-parse", "--short=12", "HEAD").strip()}'
              f'{" + working tree" if changed.worktree else ""}):')
        print('\n'.join(reasons))
        for row in finished:
            print(f'  {row.name:<9} {"pass" if row.ok else "FAIL":<4} {row.seconds:7.1f} s  {row.cpu:7.1f} cpu-s  {row.summary}')
        for name in unrun:
            print(f'  {name:<9} not run (after {failed.name} failed)')
        for note in notes:
            print(f'  note: {note}')
        print(f'  result: {"FAIL " + elapsed + "; logs: " + str(scratch) if failed else "pass"}')
        if not failed:
            print(pass_line)
    elif failed:
        print(f'FAIL {elapsed} · {failed.name} failed{", not run: " + ", ".join(unrun) if unrun else ""}'
              f' (logs: {scratch})')
    else:
        print(pass_line)
        for note in notes:
            print(f'note: {note}')
    # Successful runs discard their logs. Keep the compiler roles in the saved receipt.
    roles = [row.summary for row in finished if row.name == 'cli-smoke']
    return None if failed else '\n'.join([pass_line, *(f'note: {note}' for note in notes), *reasons, *roles])


def dry_run(title, changed, routes, steps, notes, compiler_mode, verbose=False):
    if verbose:
        print_changes(f'{title} (dry run)', changed, routes)
        for step in steps:
            what = show(step.argv) if step.argv else f'in-process {step.run.__name__}'
            print(f'  step {step.name}: {what}\n        why: {step.why}')
    else:
        print(headline(f'{title} (dry run)', changed, routes, target(changed)))
        for step in steps:
            print(f'  step {step.name}: {short(step)} ({step.why})')
    if needs_bootstrap(steps):
        print(f'  prerequisite bootstrap: verified Kova seed → {compiler_mode} compiler')
    if not steps:
        print('  nothing to check')
    for note in notes:
        print(f'  note: {note}')
    return 0


def receipt_root():
    return Path(git('rev-parse', '--path-format=absolute', '--git-common-dir').strip()) / 'kova-test'


def worktree_tree(scratch):
    # Keep transient trees/blobs as well as the temporary index out of the repository.
    objects = scratch / 'objects'
    objects.mkdir(exist_ok=True)
    alternate = git('rev-parse', '--path-format=absolute', '--git-path', 'objects').strip()
    env = dict(os.environ, GIT_INDEX_FILE=str(scratch / 'index'), GIT_OBJECT_DIRECTORY=str(objects),
               GIT_ALTERNATE_OBJECT_DIRECTORIES=alternate)
    (scratch / 'index').unlink(missing_ok=True)
    tracked = subprocess.check_output(['git', 'ls-files', '--stage', '-z'], cwd=ROOT)
    subprocess.run(['git', 'update-index', '-z', '--index-info'], cwd=ROOT, env=env, input=tracked, check=True)
    git('add', '-A', env=env)
    return git('write-tree', env=env).strip(), env


def fast_base(ref, tree):
    if ref is None:
        head, ref, head_tree = git('rev-parse', 'HEAD', 'main', 'HEAD^{tree}').splitlines()
        if head == ref:
            if tree != head_tree or git('diff-index', '--cached', '--name-only', head, '--'):
                return head
            try:
                base = commit('HEAD~1')
            except subprocess.CalledProcessError:
                raise SystemExit('test.py: fast: HEAD is a root commit; there is no HEAD~1 to compare against') from None
            print('fast: clean tree at main; comparing against HEAD~1')
            return base
    return git('merge-base', '--', ref, 'HEAD').strip()


NATIVE_STEPS = {'compiler-build', 'compiler-tests', 'cases', 'check', 'api', 'docs', 'cli-smoke', 'difftest',
                'core', 'probes', 'std-check', 'value-fuzz', 'c-table-parity', *SUPPLEMENTAL, *TARGETS}


def fast(args):
    start = time.monotonic(), usage()[0]
    drivers = args.receipts or ()
    plan = dict(development=X86_LINUX, filters=args.filter or (), only='compiler-receipts' if drivers else args.only,
                snapshot_checks=True, update=args.update, cold=args.no_cache, receipt_drivers=drivers,
                compiler_mode=args.compiler_mode)
    scratch = Path(tempfile.mkdtemp(prefix='kova-fast.', dir='/var/tmp'))
    keep_logs = False
    try:
        tree, env = worktree_tree(scratch)
        base = fast_base(args.base, tree)
        changed = changes(base, worktree=True, end=tree, env=env)
        routes, steps, notes, compiler_mode = fast_plan(
            changed, scratch=Path('<scratch>') if args.dry_run else scratch, **plan)
        # A cached verdict cannot attest to the actual builder, runtime, external ratchet candidate or probe headers.
        cacheable = not (args.update or plan['only'] == 'command-ratchet' or needs_bootstrap(steps)
                         or any(step.name == 'probe-c' for step in steps))
        darwin = None
        if not args.dry_run and any(str(scratch / 'bootstrap/target/bin/kova') in (step.argv or ()) for step in steps):
            try:
                darwin = native_assets.darwin(ROOT, scratch)
            except verify_switch.NotRun as exc:
                routes, steps, notes, compiler_mode = fast_plan(changed, scratch=scratch, no_darwin=exc, **plan)
                if not steps:
                    print(*notes, sep='\n')
                    return 0
        if not args.dry_run and cacheable:
            key = hashlib.sha256(json.dumps([tree, base, plan['filters'], plan['only'], *drivers]).encode()).hexdigest()
            receipt = receipt_root() / 'fast' / key
            if receipt.is_file() and not args.no_cache:
                # The pass line, then its notes (what didn't run and why).
                line, *notes = receipt.read_text().rstrip().split('\n')
                print(f'PASS {cost(start, scratch)} · saved (same tree, base and selection) · previous: {line}')
                for note in notes:
                    if args.verbose or note.startswith('note:'):
                        print(note)
                return 0
        if args.dry_run:
            return dry_run('fast', changed, routes, steps, notes, compiler_mode, verbose=args.verbose)
        result = run_steps('fast', changed, routes, steps, notes, scratch,
                           verbose=args.verbose, index_env=env, source=tree, start=start, update=args.update,
                           compiler_mode=compiler_mode, darwin=darwin)
        if result is None:
            keep_logs = True
            return 1
        if cacheable:
            receipt.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile(mode='w', dir=receipt.parent, delete=False) as out:
                out.write(result + '\n')
            Path(out.name).replace(receipt)
        return 0
    except (OSError, ValueError, subprocess.CalledProcessError):
        print(f'FAIL {cost(start, scratch)}', flush=True)
        raise
    finally:
        if keep_logs:
            shutil.rmtree(scratch / 'objects', ignore_errors=True)
            for staged in scratch.glob('*-cases'):  # the cases the steps ran on copies of
                shutil.rmtree(staged, ignore_errors=True)
            (scratch / 'index').unlink(missing_ok=True)
        else:
            shutil.rmtree(scratch)


# ── main and full ───────────────────────────────────────────────────────────────────────────

MAIN_REF = 'refs/heads/main'


def commit(revision):
    return subprocess.check_output(['git', 'rev-parse', '--verify', '--end-of-options', f'{revision}^{{commit}}'],
                                   cwd=ROOT, text=True, stderr=subprocess.DEVNULL).strip()


def ancestor(sha, tip):
    return subprocess.run(['git', 'merge-base', '--is-ancestor', sha, tip], cwd=ROOT).returncode == 0


def green_base(ref, sha):
    # An empty range selects everything. The first commit is not a known pass:
    # comparing against it could omit a lane whose inputs never changed.
    try:
        green = commit(ref)
    except subprocess.CalledProcessError:
        return sha
    return green if ancestor(green, sha) else sha


@contextmanager
def detached(sha):
    with tempfile.TemporaryDirectory(prefix='kova-test.', dir='/var/tmp') as scratch:
        checkout = Path(scratch) / 'source'
        try:
            git('worktree', 'add', '--quiet', '--detach', str(checkout), sha)
            # Marks it as a run's own checkout, where target_cases.py runs a whole target lane.
            (Path(git('rev-parse', '--absolute-git-dir', cwd=checkout).strip()) / RUN_CHECKOUT).touch()
            yield checkout
        finally:
            if (checkout / '.git').is_file():
                git('worktree', 'remove', '--force', str(checkout))


# A run checks a commit, never a working tree, and one lock serialises every run in the repository:
# Only an explicit candidate lane has an input from a linked working tree.
REFUSED = ('main and full run only from the main checkout, not from a linked worktree (--dry-run works anywhere).\n'
           'Check your own work with `python3 tools/test.py fast` (narrow it with --filter CASE or --only STEP) '
           'and `kova test <case dir>`;\n'
           'the whole-corpus and heavy lanes run on main after the change lands. '
           'Report this refusal; do not work around it (retry loops, flock, another checkout).')


@contextmanager
def run_lock(root, holder, *, wait):
    """The repository's one main/full run lock, `holder` written into it while held.

    A busy lock prints its holder, then waits; without `wait`, yields None instead."""
    with (root / 'run.lock').open('a+') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            lock.seek(0)
            running = lock.read().strip() or 'starting a run'
            if not wait:
                print('test.py: already running: ' + running, file=sys.stderr)
                yield None
                return
            print('test.py: waiting for the running check: ' + running, file=sys.stderr, flush=True)
            fcntl.flock(lock, fcntl.LOCK_EX)
        lock.seek(0)
        lock.truncate()
        lock.write(holder + '\n')
        lock.flush()
        try:
            yield lock
        finally:
            lock.seek(0)
            lock.truncate()


def integrated(args):
    tier, only = args.command, args.only
    qualification = command_qualification()
    if qualification and (tier != 'main' or only != 'compiler-package'):
        raise ValueError('KOVA_COMMAND_QUALIFY requires main --only compiler-package')
    if only == 'compiler-package' and args.candidate:
        raise ValueError('compiler-package requires the development bootstrap')
    candidate_lane = tier == 'main' and args.candidate and only in batch.CANDIDATE_LANES
    if args.reference_prefix and not (candidate_lane and only in batch.INSTALLED_LANES):
        raise ValueError('--reference-prefix needs main --candidate KOVA --only ' + '|'.join(sorted(batch.INSTALLED_LANES)))
    if not (args.dry_run or candidate_lane or main_checkout()):
        raise ValueError(REFUSED)
    # A machine runs what it can (batch.not_here): x86-64 Linux every lane but the target lanes it has no route to;
    # a target's own machine its lane, as the whole tier's, with the lanes every machine runs (batch.EVERY_MACHINE). A
    # lane it leaves to another machine fails here, so that the exit code alone never reads as a pass; CI starts a lane
    # only on the machines that run it (tests.yml).
    if only and (why := batch.not_here(only)):
        raise ValueError(f'{only}: {why}: nothing to run')
    if not (only or X86_LINUX):
        if not IN_PLACE_LANE:
            raise ValueError(f'{tier} runs on x86-64 Linux or on a target lane\'s own machine, not on {host_target()}')
        only = IN_PLACE_LANE
    tip = commit(MAIN_REF)
    if args.branch:
        try:
            sha = commit(args.branch)
        except subprocess.CalledProcessError:
            raise ValueError(f'not a commit: {args.branch}') from None
    else:
        try:
            sha = commit(args.at) if args.at else tip
        except subprocess.CalledProcessError:
            raise ValueError(f'not a commit: {args.at}') from None
        if not candidate_lane and not ancestor(sha, tip):
            if not only:
                raise ValueError(f'{sha} is not an ancestor of main; use --branch {args.at} for a whole branch check')
            merge_base = git('merge-base', tip, sha).strip()
            branch_diff = changes(merge_base, worktree=False, end=sha)
            if not any(re.match(LANE_PATHS[only], path) for path in branch_diff.paths):
                raise ValueError(f'{sha} is not an ancestor of main and does not change the tooling for {only}')
    root = receipt_root()
    shard = getattr(args, 'shard', None)
    if shard and (not X86_LINUX or only or args.branch or args.candidate or os.environ.get('GITHUB_ACTIONS') != 'true'):
        raise ValueError('--shard needs a whole hosted x86-64 main run')
    suffix = f'-{shard}' if shard else f'-{only}' if only else '-branch' if args.branch else ''
    if args.candidate:
        if only and only not in batch.CANDIDATE_LANES:
            raise ValueError(f'{only} does not test a candidate compiler')
        # Even identical compiler bytes can be paired with different runtime files.
        # Never resume, borrow or publish a pass for an external install.
        if not X86_LINUX:
            raise ValueError('--candidate needs x86-64 Linux')
        candidate = args.candidate.absolute()
        if not candidate.is_file() or not os.access(candidate, os.X_OK):
            raise ValueError(f'not an executable: {candidate}')
        suffix += '-candidate-' + uuid.uuid4().hex
    if qualification:
        # Neither a saved package pass nor a previous qualification proves this substitution.
        suffix += f'-{qualification}-{uuid.uuid4().hex}'
    directory = root / tier / (sha + suffix)
    ref = f'refs/kova-test/{tier}-green'
    report = directory / 'REPORT.md'
    saved = directory / 'result'

    roles = {}
    if not args.candidate and (X86_LINUX or os.environ.get('GITHUB_ACTIONS') == 'true'):
        roles = batch.development_roles(tier, only, host_target())
    builder = seed_build.main_builder() if roles else None
    if 'development_groups' in roles and 'archive' in builder:
        builder['darwin'] = os.environ.get('DARWIN_MANIFEST')

    def same_inputs(config):
        return (config.get('builder') == builder and all(config.get(key) == roles.get(key)
                for key in ('compiler', 'development_groups')))

    def prepare():
        if (directory / 'plan.json').is_file():
            config = batch.read_plan(directory, sha)
            if not same_inputs(config):
                raise ValueError(f'{directory}: incompatible compiler in interrupted plan')
            changed = changes(config['base'], worktree=False, end=sha)
        else:
            base = green_base(ref, sha)
            previous = root / tier / base / 'ordinary-cases.jsonl'
            changed = changes(base, worktree=False, end=sha)
            config = batch.configure(tier, only, changed, previous, branch=bool(args.branch))
            if qualification:
                config['command_qualification'] = qualification
            if shard:
                config['shard'] = shard
            if roles:
                config.update(roles, builder=builder)
            if args.candidate:
                config['compiler'] = str(candidate)
                if args.reference_prefix:
                    config['reference_prefix'] = str(args.reference_prefix.resolve(strict=True))
            if config['full'] and not only:
                config['lane_order'] = batch.timed_lane_order(batch.green_full_receipts(root))
            main = root / 'main' / sha
            # A whole `full` takes the lanes `main` already passed on this commit, planned the same.
            if tier == 'full' and not (only or args.branch or args.candidate) and (main / 'plan.json').is_file():
                if reuse := batch.reuse(config, batch.Support.at(sha), main):
                    config['reuse'] = reuse
        return config, changed

    if args.dry_run:
        config, changed = prepare()
        batch.print_plan(config, batch.Support.at(sha), changed, sha=sha, verbose=args.verbose)
        return 0

    root.mkdir(parents=True, exist_ok=True)
    with run_lock(root, f'{tier} {sha}; report: {report}', wait=not args.no_wait) as lock:
        if lock is None:
            return 75
        # A run that waited may find this commit already judged.
        if saved.is_file():
            if (batch.compatible_verdicts(directory) is not None
                    and same_inputs(batch.read_plan(directory, sha))):
                if roles and not shard:
                    seed_build.seed.verify(seed_build.location(builder['manifest']), builder['manifest'])
                verdict = saved.read_text().strip()
                print(f'{verdict.upper()} · saved; report: {report}')
                return int(verdict != 'pass')
            # Replan without old lane passes, and don't pair the old result with the new verdicts.
            (directory / 'plan.json').unlink(missing_ok=True)
            saved.unlink()
        config, changed = prepare()
        with detached(sha) as checkout, batch.in_checkout(checkout):
            verdict = batch.execute(directory, config, changed, sha, lock.fileno(), verbose=args.verbose)
        if verdict == 'pass' and not (shard or only or args.branch or args.candidate):
            if left := batch.left_to_others(config, batch.Support.at(sha)):
                print(f'{ref} not moved: this machine passed its share of {tier}, not {", ".join(left)}')
            else:
                git('update-ref', ref, sha)
        if verdict != 'incomplete':
            batch.write(saved, verdict + '\n')
        return int(verdict != 'pass')


def interrupt(_signum, _frame):
    raise KeyboardInterrupt


def options(text):
    parts = [p for p in text.split(',') if p]
    if not parts:
        raise argparse.ArgumentTypeError('expected comma-separated parts: ' + FILTER_FORMS)
    return parts


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='command', required=True)
    fast_parser = sub.add_parser('fast', help='Debug checks for what changed in the working tree')
    fast_parser.add_argument('--base',
                             help='compare with the merge base of this ref (default: main; HEAD~1 if clean at main)')
    fast_parser.add_argument('--filter', type=options, metavar='CASE[,CASE...]',
                             help='add cases to those routed by the diff: ' + FILTER_FORMS)
    selection = fast_parser.add_mutually_exclusive_group()
    selection.add_argument('--only', choices=FAST_ONLY, help='run this check alone')
    selection.add_argument('--receipts', metavar='DRIVER[,DRIVER...]',
                           help='build the compiler and run only these receipt drivers')
    fast_parser.add_argument('--compiler-mode', choices=('development', 'release'),
                             help='override how fast builds the local compiler on x86-64 Linux, not what it builds')
    fast_parser.add_argument('--no-cache', action='store_true',
                             help="run compiler/'s package tests without their pass cache, even where a receipt "
                                  'says this tree passed')
    # A single-dash multi-letter option would let argparse accept even bare -D.
    fast_parser.add_argument('-D', dest='update', choices=['update=true'], metavar='update=true',
                             help='regenerate snapshots for the explicit --filter with --only cases; with --only '
                                  'TARGET, record the cases that pass there')
    main_parser = sub.add_parser('main', help='whole-corpus and diff-routed checks on a commit of main')
    main_parser.add_argument('--shard', choices=batch.SHARDS, help='one part of a hosted x86-64 run')
    full_parser = sub.add_parser('full', help='every lane on a commit of main')
    for tier, parser in [('main', main_parser), ('full', full_parser)]:
        source = parser.add_mutually_exclusive_group()
        source.add_argument('--at', metavar='SHA', help='commit to check (default: tip of main)')
        source.add_argument('--branch', metavar='REF', help='run every lane on this commit, which need not be on main')
        parser.add_argument('--only', choices=batch.available_lanes(tier), help='run this lane and its prerequisites')
        parser.add_argument('--reference-prefix', type=Path, help='use installed reference tools for a single candidate lane')
        parser.add_argument('--candidate', type=Path, metavar='KOVA', help='test this installed kova on x86-64 Linux')
        parser.add_argument('--no-wait', action='store_true', help='exit 75 instead of waiting while another run holds the lock')
    for parser in (fast_parser, main_parser, full_parser):
        parser.add_argument('--dry-run', action='store_true', help='print the plan and why; run no checks')
        parser.add_argument('-v', '--verbose', action='store_true', help='show commands and detailed output')
    args = p.parse_args(argv)
    if args.command == 'fast':
        args.update = args.update is not None
        if args.receipts is not None:
            names = args.receipts.split(',')
            if not all(re.fullmatch(r'[a-z0-9_]+', name) for name in names):
                fast_parser.error('--receipts requires comma-separated driver names')
            args.receipts = sorted(set(names))
        if args.update and not ((args.only == 'cases' and args.filter) or args.only in TARGETS):
            fast_parser.error('-Dupdate=true requires --only cases and --filter CASE[,CASE...], '
                              'or --only TARGET (its passing cases, those --filter selects or every case)')
        if args.filter:
            try:
                args.filter = case_filter(args.filter, case_paths(ROOT))
            except ValueError as error:
                fast_parser.error(str(error))
        return fast(args)
    if args.branch and args.only:
        p.error('--branch runs every lane and cannot take --only')
    return integrated(args)


if __name__ == '__main__':
    from no_core_dumps import no_core_dumps
    no_core_dumps()  # for every check and program it starts
    signal.signal(signal.SIGTERM, interrupt)
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit('test.py: interrupted') from None
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        raise SystemExit(f'test.py: {exc}')
