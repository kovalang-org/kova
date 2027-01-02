#!/usr/bin/env python3
"""Kova's one test entry point (tools/gate/README.md, "tools/test.py").

  fast   The working-tree change itself, on any branch: does it build, is it formatted and lint-clean, do
         its own units and its own cases pass (those it touches and those it routes to), as fast as it can,
         since everyone who changes the code runs it. On x86-64 Linux main's compiler-package lane runs
         the whole package, command comparison and crash checks. Allow minutes including
         bootstrap; see tools/gate/README.md for measurements. The scheduled runs cover the broader checks
         (`main` every 30 minutes, `full` nightly, on GitHub-hosted runners):
         kova check of every case (main's kova-check lane), linux-arm64 beyond the changed cases (main's
         linux-arm64 lane; a change to the lane's own tooling runs a sample), checked-heap, sanitized-runtime
         and written-static over a runtime change's routed cases (main's checking-heap, sanitized-runtime and
         written-static lanes), the documentation examples after a compiler change (main's check-docs
         lane), the runtime's C suite beyond
         this machine (main's runtime-conformance lane, on each CI machine), the self-checking programs
         and the damaged source files but after a change to their generator (main's value-fuzz and source-fuzz
         lanes), the differential, the fuzzers and the native probes. fast notes each one the change routes, and --only STEP runs it by hand. A commit
         that adds to fast or widens a step states the step's measured cost and what it catches that the
         scheduled runs would catch too late (tools/gate/README.md, "Working-tree checks"). It runs on a Mac and on arm64
         Linux too, its cases as that machine's lane's passes; what checks x86-64 Linux alone says it didn't run.
  main   Whole-corpus checks and diff-routed lanes on a commit of main.
  full   Every lane on a commit of main.

main and full run from the main checkout only, one at a time per repository: a second run waits.

Use --dry-run to show the plan or -v for commands and detailed output.
Don't wrap this script in heavy.sh: checks take their own tokens.
"""

import argparse
import ast
from collections import Counter
from collections.abc import Callable
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from contextlib import contextmanager
import fcntl
import hashlib
import io
import json
import os
from dataclasses import dataclass, field
from functools import cache, partial
from pathlib import Path
import re
import resource
import shlex
import shutil
import signal
import stat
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
#   case_select  `fast`: extra whole case names computed from the diff and fixtures
#   probes  `fast`: native-probes name prefixes, for a change to a probe's own files alone (its directory, the
#           case source it builds), to the source a probe reads, to the compiler's C, which little else tests, or to
#           generated code, how a page is made or C objects are reused, whose probes take seconds; other changes route main's
#           native-probes instead
#   fast    `fast`: extra checks: 'api' (std/API.txt), 'std-docs' (std doc coverage and links),
#           'checked-heap', 'sanitized-runtime' (those modes over the changed and routed cases),
#           'value-fuzz' (soundness/value_fuzz.py, seeds FAST_VALUE_SEEDS: a change to the generator itself),
#           'source-fuzz' (soundness/source_fuzz.py, FAST_SOURCE_COUNT damaged files: a change to the mutator itself),
#           'mixed-fuzz' (soundness/mixed.py, a few functions of each area with a fixed seed: a change of the language
#           that its programs or kits don't follow, or of the generator),
#           'cli-smoke' (one item per CLI-output consumer), 'check' (`kova check` of the changed and routed
#           cases; main's kova-check checks every case),
#           'docs' (check_docs.py), 'std-check' (std's own source),
#           'check sample' (the 'check' step over target_cases.sample of every subject too),
#           'probe-c' (tests/probes/compile_c.py: every probe C host of the runtime still compiles, x86-64 and
#           arm64 Linux, nothing run),
#           'runtime-conformance' (runtime_conformance.py: the runtime's C suite on this host; with
#           --only runtime-conformance also for aarch64 Linux under qemu-user where it is installed, and for
#           aarch64 macOS built only with an SDK),
#           'reuse' (incremental/reuse.py: commands that reuse a store against clean ones, over fixed edits with check and build;
#           --only runs the native lanes’ matrix of commands and programs),
#           'orders' (incremental/orders.py: what each unit of code read, with the units made in another order),
#           'record-cost' (incremental/record_cost.py: what a check spends, and a first one on recording, against their limits),
#           'test-passes' (incremental/test_passes.py: edits that each change a test's outcome, with kept passes and none),
#           'heavy-queue' (gate/check_heavy.py: heavy.sh's queue, on a private one),
#           'linux-arm64 cases' (the target lane under qemu-user over the cases the diff touches or --filter adds),
#           'linux-arm64' (the same, and a fixed sample of runnable cases,
#           target_cases.sample, 3 a subject), 'browser-wasm cases' and 'browser-wasm' (the same of a page's
#           programs, 4 a subject in node)
#   hand    `fast`: checks the route would add that `fast` leaves to the scheduled main run, which covers them
#           (HAND says where); fast notes each, and runs it with --only STEP: 'docs' (check_docs.py: every
#           documentation example, with the changed compiler), 'check sample' (kova check of
#           target_cases.sample over every subject), 'linux-arm64' (above), 'linux-arm64 corpus' and
#           'browser-wasm corpus' (the lane over every case), 'checked-heap', 'sanitized-runtime', 'written-static' (over the routed cases; main's lanes
#           of the first two add them: main_cases), 'runtime-conformance targets' (that suite for arm64 Linux and macOS)
#   python  `fast`, and the batch's python-tests beside GATE_PYTHON: folders of Python unit tests
#   gate    main: lanes beyond the always-on checks (GATE_ALWAYS)
C_ABI = ('c_library', 'export', 'cabi')
RUNTIME_LANES = frozenset({'sanitized-runtime', 'written-static', 'runtime-probes'})
# What the browser's runtime is built from, and `std`'s C, whose results a page's 32-bit sizes may change: no machine's
# own suite runs either.
BROWSER_RUNTIME = (r'lib/runtime/(?!os/(?:windows|linux|darwin|posix)/)'
                   r'|tools/(?:(?:build_runtime|browser)\.py$|(?:runtime_browser|wasm_run|std_c_test)\.)|lib/std/.*\.[ch]$')
CORE_SOURCE = r'(?:cmd/kova/|src/(?:(?:core|mir|checked)/|start\.|native_|target_route|route_gap|check_report))'


@dataclass(frozen=True)
class Route:
    why: str
    paths: str
    lines: str | None = None
    cases: tuple = ()
    case_globs: tuple = ()
    case_text: tuple = ()
    case_select: Callable | None = None
    probes: tuple = ()
    fast: frozenset = frozenset()
    hand: frozenset = frozenset()
    python: tuple = ()
    gate: frozenset = frozenset()


# The Python unit-test folders the batch python-tests lane runs; `fast` runs each for changes in its own area.
GATE_PYTHON = ('tools/gate', 'tools')

# Kova modules split several former files (notably the driver, instruction
# encoders and checker). Match their contracts, including tests and generated inputs.
KOVA_NATIVE = (r'src/(?:(?:abi|core|lower|mir|native|opt|image|link|target)/|native_|cross_cc|target_route'
               r'|sanitized_image|c_build/system_link|(?:build|run|test)_command|test_cache|backend_report|route_gap'
               r'|library_outputs|checker/target_limit|seam/fragment_hashes)')
KOVA_ABI = r'src/(?:abi/|core/(?:c_entries|(?:plan_)?foreign))'
KOVA_CLI = (r'(?:cmd/kova/|src/(?:start\.|command_|\w+_command\.|\w+_report\.|diag/|host/(?:io_failure|child)'
            r'|test_|build_outputs|library_outputs|output_products|native_|target_route|route_gap|core/backend_report'
            r'|build_package_c|c_build/cross|c_objects|format_probe|package_io|hosted/launch|sanitized_image'
            r'|source_std|std_executable|release_std|std_units|checker/target_limit))')


def checker_lines(lines):
    return [line for line in lines if line.strip() and not line.lstrip().startswith('//')]


def quoted_codes(lines):
    return {code for line in lines for code in re.findall(r'"([a-z][a-z0-9-]*)"', line)}


def checker_diagnostics(changed, hits, snapshots, notes):
    # Include removed codes, and codes asserted in checker tests: the case may now report a different error.
    checker, related, explained = set(), set(), set()
    for hit in hits:
        edits = checker_lines(changed.lines(hit.string))
        if not edits:
            continue
        if not hit.string.startswith('src/checker/'):
            related.update(quoted_codes(edits))
            continue
        edited = quoted_codes(edits)
        checker.update(edited)
        # A lookup can change which error fires without editing the report. Find snapshots exercising
        # one implementation file heavily. Neither unrelated edits nor platform variants add together.
        path = ROOT / hit.string
        if path.suffix != '.kova' or path.name.endswith('.test.kova'):
            continue
        # For a deleted file (including the old side of a rename), the diff holds its entire body.
        codes = quoted_codes(checker_lines(path.read_text().splitlines())) if path.is_file() else edited
        if codes:
            _, by_code = snapshots()
            reports = Counter(snapshot for code in codes for snapshot in by_code.get(code, ()))
            matches = {snapshot.parent.name for snapshot, count in reports.items() if count >= 20} - explained
            if matches:
                notes.append(f'20+ reports matching codes in {hit.string}: {", ".join(sorted(matches))}')
                explained.update(matches)
                yield from matches
    quoted = checker | related
    if not quoted:
        return
    _, by_code = snapshots()
    # A new code can replace cannot-check before any snapshot names it. A lone word may just be prose.
    fallback = not checker.isdisjoint(by_code) or any('-' in code for code in checker)
    # Broad codes like type-mismatch can cost over 25 CPU-s alone.
    for code in quoted & by_code.keys():
        names = {snapshot.parent.name for snapshot in by_code[code]}
        if len(names) <= 20:
            yield from names
    if fallback:
        yield from {snapshot.parent.name for snapshot in by_code.get('cannot-check', ())}


def simulated_http_runs(changed, hits, snapshots, notes):
    # A server's random draws can reorder the output of a simulated program. Imports and world creation
    # need not be in the same file. Leave the much larger set of test-only clients and servers to CI.
    for runs in (ROOT / 'tests/cases').glob('*/*/runs.txt'):
        sources = '\n'.join(p.read_text(errors='replace') for p in runs.parent.rglob('*.kova') if p.is_file())
        if 'std::http' in sources and 'testing::World' in sources:
            yield runs.parent.name


ROUTES = (
    Route('library, runtime or vendored source', r'(?:lib|vendor)/(?!.*\.md$)',
          hand=frozenset({'docs'}), gate=frozenset({'value-fuzz'})),
    Route('C reader archive', r'(?:vendor/(?:aro|cread)/(?!.*\.md$)|src/c_table/kova_cread\.h$|tools/(?:cread|check_cread_archive)\.py$)',
          fast=frozenset({'cread-archive'})),
    Route('C table parity', r'(?:src/c_table/|c\.h$|vendor/(?:aro|cread)/(?!.*\.md$)'
          r'|tools/selfhost/c_table(?:/(?!.*\.md$)|_parity\.py$))', fast=frozenset({'c-table-parity'})),
    # What a program for arm64 Linux is made of: by hand, a sample of the cases that pass there.
    Route('code generation or std', KOVA_NATIVE + r'|lib/std/(?!.*\.md$)',
          fast=frozenset({'linux-arm64 cases'}), hand=frozenset({'linux-arm64'})),
    # How a program for arm64 Linux is built: by hand, every case.
    Route('arm64 code', r'src/(?:abi/arm|native/arm64/|mir/(?:emit_arm64|env)|link/elf|target/|target_route)',
          fast=frozenset({'linux-arm64 cases'}), hand=frozenset({'linux-arm64 corpus'})),
    # The lane's own tooling, which runs and judges the cases: the sample; by hand, every case.
    Route('arm64 case lane', r'(?:tests/targets/(?!browser)|tools/target_cases\.py$)',
          fast=frozenset({'linux-arm64'}), hand=frozenset({'linux-arm64 corpus'})),
    # A page's programs: how they are made, their runtime, and what runs and judges them.
    Route('programs for a browser', r'(?:src/(?:link/)?wasm/|lib/runtime/(?:os/browser|arch/wasm)/|tests/targets/browser'
          r'|tools/(?:target_cases|browser_lane|browser)\.py$|tools/wasm_run\.mjs$)',
          fast=frozenset({'browser-wasm'}), hand=frozenset({'browser-wasm corpus'})),
    Route('playground compiler', r'(?:tools/playground/(?:stage\.py|root/|.*\.kova$)|src/(?!.*\.test\.kova$)[^/]+\.kova$)', fast=frozenset({'playground'})),
    Route('browser std', r'src/(?:browser_(?:std|headers)|std_headers|std_templates|std_suggestions|release_std|source_std)\.kova$'
          r'|tools/playground/std\.mjs$',
          probes=('page-std',), gate=frozenset({'native-probes'})),
    Route('browser std imports', r'lib/std/.*\.kova$', lines=r'\s*import\b',
          probes=('page-std',), gate=frozenset({'native-probes'})),
    Route('how a page is made', r'src/(?:(?:(?:link/)?wasm|js|browser)/|(?:page_tests|page_run|build_page)\.kova$|package/page_files\.kova$)|lib/runtime/os/browser/',
          probes=('page-c', 'page-calls', 'page-handles', 'page-library', 'page-memory', 'page-modules', 'page-panics', 'page-promises', 'page-run', 'page-tests', 'page-waits', 'page-words', 'wasm-operators'),
          gate=frozenset({'native-probes'})),
    # The case runner's own checks: its check mode over a sample of every subject too.
    Route('case runner', r'tools/gate/(?:check_cases|run_cases|written_cases|case_cache|case_runtime|case_program|case_snapshot|case_files|case_watch)\.py$',
          fast=frozenset({'check sample'})),
    Route('written runner', r'tools/gate/(?:written_cases|case_program)\.py$', fast=frozenset({'linux-arm64', 'browser-wasm'})),
    # Build the compiler, then test the edited modules (fast_plan's kova_steps).
    Route('compiler package', r'(?:src/|cmd/|c\.h$|kova\.toml$|tools/std_demand\.txt$)',
          fast=frozenset({'compiler-check', 'compiler-tests', 'facts-witnesses', 'reuse', 'record-cost'})),
    # Whole-package discovery also diagnoses stray sources and reads the optional JS module.
    Route('package layout', r'(?:[^/]*\.kova|js\.js)\Z', fast=frozenset({'compiler-check'})),
    Route('test passes', r'tools/incremental/(?:test_passes\.py$|roads/)', fast=frozenset({'test-passes'}), python=('tools',)),
    Route('reuse lanes', r'tools/incremental/(?:reuse|\w+_programs|planted|mutate|kit/)', fast=frozenset({'reuse'}), python=('tools',)),
    Route('record cost', r'(?:tools/incremental/record_cost\.py$|bench/ape/kova/|bench/build_scale/gen\.py$|bench/common\.py$)',
          fast=frozenset({'record-cost'}), python=('tools',)),
    Route('order lane', r'tools/incremental/(?:orders|reuse|kit/)', fast=frozenset({'orders'}), python=('tools',)),
    Route('compiler implementation', r'(?:src/|cmd/|c\.h$|kova\.toml$)',
          hand=frozenset({'docs'}), gate=frozenset({'value-fuzz', 'source-fuzz'})),
    # Standalone formatter examples: what it reads (lexer, parser, syntax tree, doc comments) and the command.
    Route('compiler comparison', r'(?:tools/selfhost|src/(?:lexer|parser|ast|doc)|cmd/kova_format)/',
          fast=frozenset({'selfhost'})),
    Route('self-host tools', r'tools/selfhost/', python=('tools/selfhost',)),
    Route('docs', r'(?:docs/.*\.md$|tools/(?:check_docs(?:_integration)?|test_check_docs|unwrap_md)\.py$)',
          fast=frozenset({'docs'})),
    # Each std module's C, built for programs and libraries; a library's object keeps its exports alone.
    Route('std C', r'src/(?:c_build/|build_package_c|std_|target/cflags|sanitized_image|seam/fragment_hashes)|'
          r'(?:lib/std/.*\.(?:c|h|S|inc)|lib/std/kova\.toml)$',
          cases=('crypto', 'math', 'password')),
    Route('std C on a page', r'lib/std/.*\.[ch]$', fast=frozenset({'runtime-conformance'})),
    Route('library symbols', r'src/(?:library_outputs|link/elf_keep)', cases=C_ABI),
    # Whether a warm build reuses every C object: a flag the cache refuses recompiles all C each build.
    Route('C object cache', r'src/(?:c_build/|c_objects|c_input|build_package_c|target/cflags|program_receipt'
          r'|host/(?:include_trace\.kova$|host\.h$|os/[^/]+/include_trace\.h$))',
          probes=('warm-object-cache-system',), gate=frozenset({'native-probes'})),
    # Where C calls and entries are placed: the probe that pairs Kova and C across every shape.
    Route('C calling convention', KOVA_ABI, cases=C_ABI, gate=frozenset({'native-probes'})),
    # Only the native lanes exercise musl and the macOS SDK on their respective hosts.
    Route('runtime conformance inputs', r'tools/(?:build_runtime|macos_target)\.py$|vendor/runtime/.*\.tar\.xz$|'
          r'src/target/target\.kova$', gate=frozenset({'runtime-conformance'})),
    Route('how the runtime is built', r'tools/build_runtime\.py$', fast=frozenset({'runtime-conformance'})),
    Route('runtime conformance suite',
          r'tools/(?:runtime_(?:conformance\.py|browser\.(?:py|mjs))|browser\.py|wasm_run\.mjs|std_c_test\.c)$',
          fast=frozenset({'runtime-conformance'}), hand=frozenset({'runtime-conformance targets'}), gate=frozenset({'runtime-conformance'})),
    # The heap the macOS runtime links under names of its own.
    Route('macOS runtime heap', r'(?:vendor/mimalloc/|tools/heap_names\.py$)',
          fast=frozenset({'runtime-conformance'}), hand=frozenset({'runtime-conformance targets'}),
          gate=frozenset({'runtime-conformance'})),
    # The tables two of the tools' tests check: the arm64 encoder's and the C ABI's, whose test also reads Clang's.
    Route('arm64 instruction vectors and C ABI tables', r'src/abi/(?:arm_encode\.test\.kova$|testdata/)', python=('tools',)),
    Route('gate tools', r'tools/(?:gate/.*|test|build_runtime)\.py$', python=('tools/gate',)),
    Route('tools', r'tools/(?!gate/|selfhost/|soundness/|test\.py$).*\.py$', python=('tools',)),
    # Git hooks are Python scripts without the suffix; tools/test_private_refs.py runs them.
    Route('git hooks', r'tools/hooks/', python=('tools',)),
    # What tools/release/archive.py checks before it packs an archive.
    Route('release notices', r'THIRD_PARTY_NOTICES\.md$|kova\.toml$|vendor/(?!.*\.md$)|tools/release/(?:licenses/|notices\.sha256$)'
          r'|(?:(?:lib|vendor)/(?:.*/)?)?(?i:LICEN[CS]E|COPYRIGHT|COPYING|NOTICE)[^/]*$', python=('tools',)),
    # Which jobs a run of one lane starts: tools/gate/test_workflow.py checks it against the lanes' machines.
    Route('CI workflow', r'\.github/workflows/tests\.yml$', python=('tools/gate',)),
    # The host queue's own test (about 15 s, mostly waiting): fast's tools/gate suite leaves it to this route.
    Route('host queue', r'tools/(?:heavy\.sh|gate/(?:check|test)_heavy\.py)$', fast=frozenset({'heavy-queue'})),
    Route('probe tools and fixtures', r'tests/probes/', python=('tests/probes',)),
    # A shared header (static-runtime/layout.h) reaches other probes' hosts.
    Route('probe C hosts', r'tests/probes/(?:[^/]+/[^/]+\.[ch]|compile_c\.py)$', fast=frozenset({'probe-c'})),
    Route('probe C configurations', r'tests/probes/[^/]+/probe\.sh$', lines=r'#\s*c-check:', fast=frozenset({'probe-c'})),
    Route('soundness tools', r'tools/soundness/.*\.py$', python=('tools/soundness',)),
    Route('programs with a known answer', r'tools/soundness/(?:known_answers|state_fuzz|state_gen)\.py$|tools/soundness/state_kit/',
          python=('tools/soundness',), gate=frozenset({'value-fuzz'})),
    Route('self-checking programs', r'tools/soundness/(?:value_fuzz\.py$|declines/)', fast=frozenset({'value-fuzz'}),
          gate=frozenset({'value-fuzz'})),
    Route('damaged source files', r'tools/soundness/source_fuzz\.py$', fast=frozenset({'source-fuzz'}),
          gate=frozenset({'source-fuzz'})),
    Route('programs of many features', r'tools/soundness/mixed\w*\.py$', fast=frozenset({'mixed-fuzz'})),
    # A case's change can't change another case's outcome: the target lane runs the changed cases alone.
    # The independent check baseline binds the entire case, including its snapshot.
    Route('case', r'tests/cases/[^/]+/([^/]+)/', cases=(r'\1',), python=('tools/selfhost',),
          fast=frozenset({'checked-heap', 'linux-arm64 cases', 'browser-wasm cases'})),
    Route('command line and package lookup', r'(?:cmd/kova/|src/(?:start\.|command_|doc_command|test_selection|std_executable|release_std|std_units))',
          fast=frozenset({'api'}), gate=frozenset({'native-probes'})),
    # buildSearchIndex uses docTopicsModule's top-level Markdown and loadStdEmbedded's Kova sources.
    # Match whole std files: declarations as well as comments affect search and lookup.
    Route('doc lookup and search', r'(?s)(?:src/doc_(?:api|command|search|topics)(?:\.test)?\.kova'
          r'|docs/[^/]*\.md|lib/std/.*\.kova)\Z', case_globs=('*/*/docs.txt', '*/*/expected-doc.txt')),
    Route('language server', r'(?:tools/lsp/|src/lsp[./_])', fast=frozenset({'lsp'}), gate=frozenset({'lsp'})),
    Route('CLI output contract', KOVA_CLI + r'|tools/(?:kova_output|cli_smoke|incremental/link_edits|gate/extras)\.py$',
          fast=frozenset({'cli-smoke'})),
    Route('compile-only targets', r'src/target/target\.kova$', cases=('=compile_only_target',)),
    Route('build outputs', r'src/(?:build_outputs|library_outputs|output_products)', gate=frozenset({'native-probes'})),
    Route('package initialization', r'src/(?:package|command_line|init\.)', gate=frozenset({'native-probes'})),
    Route('Git dependencies', r'src/(?:package|command_line|add\.)',
          cases=('deps', 'err_manifest', 'doc_deps', 'doc_written_deps', 'doc_written_partial_deps'),
          gate=frozenset({'native-probes'})),
    Route('check index', r'src/(?:checker/index|index/)|tools/incremental/index_dump\.py$', probes=('check-index-file',)),
    Route('reuse file', r'src/reuse/', gate=frozenset({'native-probes'})),
    Route('native probe', r'tests/probes/([^/]+)/', probes=(r'\1',)),
    # They read these files, for what the compiler doesn't refuse: an answer that leaves something out, an open table.
    Route('checker tables', r'src/(?:tables/|cells/|checker/(?:reads|recording|slice_recording)\.kova$)', probes=('private-tables', 'whole-answers')),
    # How the compiler starts, watches and ends processes: what its own tests can't see, as they run inside it. About
    # 40 CPU-s together; a tool's test runs the include tracer.
    Route("the compiler's C", r'src/host(?:ed)?/(?:(?:core|os)/.*|hosted|host)\.[ch]$', python=('tools',),
          probes=('c-object-reuse', 'compiler-crash', 'compiler-huge-pages', 'helper-protocol', 'hosted-cleanup',
                  'hosted-rest', 'launch-in-memory', 'launch-state', 'test-fork-lifeline')),
    # C that the probes runtime-searches and password-kdf test directly.
    Route('runtime searches', r'lib/runtime/(?:core/(?:find|teddy|compare|move)|arch/[^/]+/(?:find_byte|teddy|compare))',
          gate=frozenset({'native-probes'})),
    Route('password hash', r'lib/std/password_kdf/', gate=frozenset({'native-probes'})),
    # It reads the executables of the Windows lane's programs, and nothing else here builds them.
    Route('Windows programs', r'tools/(?:build_windows\.py$|windows_(?:lane\.py$|(?:check|tls)\.c$|\w+/))',
          probes=('windows-image',)),
    # These probes build and execute the same source that the cases run hosted.
    *(Route(f'{probe} written fixture', rf'tests/cases/{case}/(?:src/)?main\.kova$', probes=(probe,))
      for case, probe in (
          ('generics/dev_generic_function_value', 'generic-code-value'),
          ('memory/dev_nested_view_error_union', 'nested-view-error-union'),
          ('memory/dev_nullable_writable_place', 'nullable-writable-place'),
      )),
    Route('std', r'lib/std/', cases=('err_module_names', 'err_internals'),
          fast=frozenset({'api', 'std-docs', 'facts-witnesses', 'std-pack-diff'})),
    # A message that suggests names of std shows them as `std: `. The search ranks a word by how many of std's
    # declarations and their docs hold it, so any of those lines can change which names it finds.
    Route('std names', r'(?:lib/std/.*|src/(?:doc_search|std_suggestions))\.kova$', case_text=('  std: `',)),
    # A panic, trace or note names a line of std as `std/<path>:<line>`: an edit that moves it changes that output.
    Route('std source', r'lib/(std/.*\.kova)$', case_text=(r'\1:',), fast=frozenset({'std-check', 'compiler-check', 'compiler-tests'})),
    Route('CRC tables', r'lib/std/checksum/tables\.kova\Z', cases=('crc_tables',)),
    # A search that found nothing can gain its first std: line.
    Route('std public signature', r'lib/std/.*\.kova$', lines=r'\s*pub\b', case_text=('`kova doc --search ',),
          fast=frozenset({'check'}), hand=frozenset({'check sample'})),
    Route('std c fn', r'lib/std/', lines=r'.*\bc fn\b', cases=C_ABI),
    # Compile the runtime as C with warnings as errors: tty-fatal covers the C library
    # and program layouts, epoll-shared covers epoll with and without sanitizers.
    # A probe's C host binds runtime names; main's runtime-probes lane would be the first to build it.
    Route('runtime', r'lib/runtime/', cases=C_ABI, gate=RUNTIME_LANES | {'runtime-conformance'},
          fast=frozenset({'runtime-conformance', 'probe-c'}),
          hand=frozenset({'checked-heap', 'sanitized-runtime', 'written-static', 'runtime-conformance targets'})),
    Route('value walks', r'src/(?:core/|opt/memory|(?:checker|tables)/.*(?:format|operators))',
          gate=frozenset({'runtime-probes'})),
    Route('link or std I/O', r'src/(?:link/|native_link|native/(?:static_)?link)|'
          r'lib/std/(?:net|io|fs|task|process)\b', gate=RUNTIME_LANES),
    Route('lowering, optimiser or native', KOVA_NATIVE + r'|src/(?:host|hosted|store)/',
          fast=frozenset({'std-pack-diff'}), gate=frozenset({'native-probes'})),
    # Disassembly, optimiser reports and allocation traces depend on the whole pipeline, including inlined std code.
    Route('generated code', r'src/(?:core|opt|mir)/|lib/std/(?:(?:mem|os|ptr)/|(?:format|slice|string)\.kova$)',
          probes=('allocator-family', 'c-float-hoist', 'condition-branches', 'copied-struct-item', 'copy-widths',
                  'field-compare', 'fixed-nest', 'float-compare-branch', 'frame-sharing', 'inline-operator-trace',
                  'inline-optional-miss', 'inline-record-loop', 'lookup-tables', 'memory-private', 'memory-sources',
                  'nullable-wide-borrow', 'registers-cold-call', 'run-stores', 'scalar-sqrt', 'selection-shapes',
                  'selection-sub-offset', 'static-symbols', 'view-array-loop', 'wasm-operators')),
    # Syntax, formatting and diagnostic handling can all change the check verdict.
    Route('front end', r'src/(?:(?:parser|lexer|ast|diag|doc)/|format_probe|fixes|apply[._]|check_report'
          r'|check_command|test_command|source_std|std_headers)',
          fast=frozenset({'check', 'mixed-fuzz'}), hand=frozenset({'check sample'})),
    Route('checker', r'src/(?:cells|checker|checked|seam|tables)/', case_select=checker_diagnostics,
          fast=frozenset({'check', 'mixed-fuzz'}), hand=frozenset({'check sample'})),
    Route('move, view or spawn rules', r'src/(?:cells|checker|tables)/',
          gate=frozenset({'ownership-fuzz'})),
    Route('crypto, x509 or tls', r'lib/std/(?:crypto|x509|tls)/',
          gate=frozenset({'tls-suites', 'native-probes'})),  # crypto-key-wipe reads what they free
    Route('bench', r'bench/', python=('bench',), gate=frozenset({'bench'})),
    # A representative few of the HTTP client's and TLS's own cases: the client, its streams and redirects; a
    # handshake each of TLS 1.3 and 1.2, and HTTPS over them; certificate verification, alone and in a handshake.
    # main's tls-suites lane runs the external suites.
    Route('simulated HTTP runs', r'lib/std/(?:http|random)/', case_select=simulated_http_runs),
    Route('HTTP client', r'lib/std/http/(?:client(?:_stream)?|redirects)\.kova$',
          cases=('=http_client', '=http_client_stream', '=http_client_redirects')),
    Route('TLS', r'lib/std/tls/', cases=('=tls13', '=tls12_flight', '=http_client_tls', '=tls_roots_asked')),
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
# few seconds on their first compile, the Windows build about 5 each time). Each script declares in `READS` the paths
# it reads, as a pattern from the repository root, and `fast` runs every lint a changed path matches, or its script or
# test does: what a lint reads is stated once, beside the code that reads it, so a file it starts to read or a file
# added where it reads is routed with no table to update. tools/gate/test_test_cli.py checks each READS against the
# files its lint opens.
LINTS = {
    'markdown': Lint('tools/unwrap_md.py', ('--check',), each=True),  # prose one line a paragraph
    'doc-links': Lint('tools/doc_links.py', ('--check',)),  # Markdown links and paths, to what exists
    'stack-policies': Lint('tools/stack_policies.py'),  # both builds guard the same continuations
    'expr-tags': Lint('tools/expr_tags.py'),  # one stable image byte per checked expression kind
    'body-state': Lint('tools/body_state.py'),  # no body starts with what the one before it left
    'checker-size': Lint('tools/checker_size.py'),  # the checker is at most 5% longer than after its last clean-up
    'compiler-c-names': Lint('tools/compiler_c_names.py'),  # development builds can keep the compiler's code
    'plain-lists': Lint('tests/probes/private-tables/private-tables.py', ('--plain',)),
    'runtime-layout': Lint('tools/runtime_layout.py'),  # the runtime's OS and processor code where they belong
    'std-c-names': Lint('tools/std_c_names.py', ('--check',)),  # std's C is in modules, their names headers current
    'heap-names': Lint('tools/heap_names.py', ('--check',)),  # the private heap's names header is current
    'windows-c': Lint('tools/build_windows.py', ('--check',)),  # the runtime, its heap and std's C, built for Windows, are whole
}
# Checks that run on every whole main or full run.
GATE_ALWAYS = ('python-tests', 'kova-check',
               'cases', 'cases-diagnostics', 'difftest', 'checking-heap', 'check-docs', 'core', 'linux-arm64',
               'macos-arm64', 'browser-wasm', 'c-table-parity')
# Lanes that main routes by change and full always includes.
GATE_TRIGGERED = ('native-probes', 'sanitized-runtime', 'written-static', 'runtime-probes',
                  'ownership-fuzz', 'value-fuzz', 'source-fuzz', 'lsp', 'tls-suites', 'bench', 'runtime-conformance')
FULL_ONLY = ('build-pairs', 'native-accept', 'hand-probes', 'matrix', 'mixed-fuzz', 'release-compile',
             'core-acceptance', 'core-lox', 'facts', 'facts-probes', 'facts-matrix', 'facts-value', 'linux-arm64-16k',
             'std-pack', 'std-pack-diff', 'wasm-gap')
SUPPLEMENTAL = ('checked-heap', 'sanitized-runtime', 'written-static')
# The case modes whose main lane runs a fixed set: a route that leaves one to main has the lane add its routed cases.
ROUTED_MODES = frozenset({'checked-heap', 'sanitized-runtime'})
# The native probes of the runtime lanes: the runtime, its I/O, heap and task support, launch.
RUNTIME_PROBES = ('static-', 'epoll-', 'hosted-', 'checked-heap', 'task-', 'child-pid-detach', 'launch-state',
                  'allocator-family', 'nonblocking-panic', 'tty-fatal', 'system-cc', 'c-ring-host',
                  'value-walk-growth-oom', 'interpolation-oom')
# A detached branch commit can run a single lane only for changes to that lane's own tooling.
# Routine inputs (compiler and runtime sources, case packages) don't authorize a whole lane.
RUNNER_CODE = r'tools/gate/(?:chunks|check_cases|run_cases|written_cases|case_\w+)\.py$'
MATRIX_CODE = r'tools/soundness/(?:gen|run|driver|packs|packed|slices|kinds|views|moves|drops|same_call)\.py$'
LANE_PATHS = {
    'c-table-parity': r'tools/selfhost/c_table(?:/|_parity\.py$)',
    'python-tests': r'(?:tools/.*\.py$|bench/test_.*\.py$|tests/probes/test_.*\.py$)',
    'kova-check': RUNNER_CODE,
    'compiler-package': r'tools/(?:gate/batch|test|selfhost/(?:oracle|formatter_smoke|frontend|compare))\.py$',
    'std-pack': RUNNER_CODE,
    'std-pack-diff': RUNNER_CODE,
    'case-containment': (r'(?:tools/heavy\.sh|'
                         r'tools/gate/(?:case_containment\.c|(?:check_containment|case_watch|check_cases|case_program)\.py))$'),
    'case-classes': RUNNER_CODE,
    **dict.fromkeys(('cases', 'cases-diagnostics', 'checking-heap', 'sanitized-runtime',
                     'written-static', 'release-compile'), RUNNER_CODE),
    'lsp': r'tools/lsp/.*\.py$',
    'difftest': r'tools/difftest[^/]*\.(?:py|jsonl)$',
    'runtime-conformance': r'tools/runtime_conformance\.py$',
    'check-docs': r'tools/check_docs\.py$',
    'native-probes': r'tests/probes/.*\.(?:py|sh)$',
    'native-accept': r'bench/native_accept\.py$',
    'bench': r'tools/gate/extras\.py$',
    'tls-suites': r'tools/(?:tls_suites/.*\.(?:sh|py)|pinned\.py)$',
    'build-pairs': r'tools/incremental/(?:.*\.py$|kit/)',
    'hand-probes': r'tools/soundness/(?:(?:driver|run|packs|packed|slices)\.py$|probes/)',
    'ownership-fuzz': r'tools/soundness/(?:fuzz|driver)\.py$',
    'value-fuzz': r'tools/soundness/(?:(?:value_fuzz|known_answers|state_fuzz|state_gen)\.py$|declines/|state_kit/)',
    'source-fuzz': r'tools/soundness/source_fuzz\.py$',
    'mixed-fuzz': r'tools/soundness/mixed\w*\.py$',
    'matrix': MATRIX_CODE,
    'facts-matrix': rf'(?:{MATRIX_CODE}|tools/facts_check\.py$)',
    'core': r'tools/core_(?:(?:check|casebook|computed|programs)\.py$|cases/)',
    'core-acceptance': r'tools/(?:core_acceptance\.(?:py|json)$|zero_cost/)',
    'core-lox': r'(?:tools/core_lox\.py$|bench/scoreboard_inputs\.py$|bench/frozen/oracle/)',
    'facts': r'(?:tools/(?:facts_check|gate/(?:check_cases|run_cases|chunks))\.py$|bench/(?:build_cost|scoreboard_inputs)\.py$)',
    **dict.fromkeys(('facts-probes', 'facts-value'), r'tools/facts_check\.py$'),
    **dict.fromkeys(('linux-arm64', 'linux-arm64-16k', 'macos-arm64'),
                    r'(?:tools/(?:target_cases|remote_run)\.py$|tests/targets/)'),
    'wasm-gap': r'tools/wasm_gap\.py$',
    'browser-wasm': r'(?:tools/(?:target_cases|browser_lane|browser)\.py$|tools/wasm_run\.mjs$|tests/targets/browser)',
}
# ─────────────────────────────────────────────────────────────────────────────────────────────

ROOT = Path(__file__).resolve().parents[1]
GATE = ROOT / 'tools/gate'
CHECK_RUNNER = str(GATE / 'check_cases.py')
HEAVY = str(ROOT / 'tools/heavy.sh')
# The copy of the compiler's package that fast builds and tests, one per checkout, kept between runs.
COMPILER_SCRATCH = ROOT / 'kova-out/fast-compiler'
sys.dont_write_bytecode = True
sys.path[:0] = [str(GATE), str(ROOT / 'tools')]
from core_check import routed_sections  # noqa: E402
from chunks import CASE_JOBS, FILTER_FORMS, case_filter, case_paths, diagnostic_only, select, stage_cases  # noqa: E402
from verdicts import DIFFTEST, MIXED, SUMMARY, c_table as table_verdict, excerpt, probe_receipts, require, source_fuzz  # noqa: E402
import compiler_package  # noqa: E402
import cread  # noqa: E402
import verify_switch  # noqa: E402
import native_assets  # noqa: E402
import seed_build  # noqa: E402
import batch  # noqa: E402
import dev_compiler  # noqa: E402
from target_cases import (DELEGATED, IN_PLACE_LANE, NATIVE, RUN_CHECKOUT, TARGETS,  # noqa: E402
                          run_env, check as target_check, host_target, load_probe_runner, missing_cross_c_tools,
                          main_checkout, pass_sample, PASSES, sample as target_sample, CHECK_SAMPLE_PER_SUBJECT,
                          REUSE, REUSE_QUICK, reuse_lanes, ORDERS, ORDERS_QUICK, RECORD_COST, TEST_PASSES)
from process_group import signal_group  # noqa: E402
from shared_host import SHARED_HOST  # noqa: E402
from selfhost.routing import CHECK_KEYS, command_ratchet, test_modules  # noqa: E402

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
    'probes': "the native probes, x86-64 Linux's programs and expectations (that machine's "
              'lane runs those that apply there)',
}


def lane_passes(lane):
    """A target's lane's passes (target_cases.Native), by the `fast` step that runs each on its machine: `cases` the
    first, a supplemental mode's step the pass in that mode."""
    return {'cases': lane.passes[0], **{flag.removeprefix('--mode='): p for p in lane.passes[1:]
                                        for flag in p.flags if flag.startswith('--mode=')}}


# The native passes available on this machine. Empty on x86-64 Linux.
HOST_PASSES = lane_passes(NATIVE[host_target()]) if host_target() in NATIVE else {}

# `fast`'s fixed self-checking programs: a regression set, the same seeds each run. Known declines pass.
FAST_VALUE_SEEDS = '0..199'
FAST_VALUE_JOBS = 6
# What `fast` compares with the std packs and without: packages whose tests link much of std's code, and `hello`, a
# program, for the images `build` and `run` make. `full` runs every case.
PACK_SAMPLE = ('hello', 'http_panics', 'release_std_shared_bodies', 'tls12')
FAST_SOURCE_COUNT = 1000  # damaged files, from seed 0
FAST_MIXED = ('--seed', '1', '--count', '24', '--modes', 'test')  # functions of each area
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
    'browser-wasm corpus': ('browser-wasm over every case', "main's browser-wasm lane runs a sample in node, and "
                            "full's every case", 'browser-wasm', 'every case'),
    # main's lanes of these two modes add the routed cases of a route that names them here (main_cases).
    'checked-heap': ('checked-heap over the routed cases', "main's checking-heap lane runs them", 'checked-heap', 'it'),
    'sanitized-runtime': ('sanitized-runtime over the routed cases', "main's sanitized-runtime lane runs them",
                          'sanitized-runtime', 'it'),
    'written-static': ('written-static over the routed cases', "main's written-static lane runs every executable case",
                       'written-static', 'it'),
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
    its own, still turns main red."""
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


def routed_cases(route, hits, snapshots):
    """The case-name filters `route` adds for the paths `hits` it matched; without `hits`, its fixed ones. A glob's
    and a text's cases are whole names (`=NAME`): a substring would also select every longer name that contains one."""
    yield from route.cases if hits is None else (m.expand(template) for template in route.cases for m in hits)
    for pattern in route.case_globs:
        for path in (ROOT / 'tests/cases').glob(pattern):
            if path.is_file():
                yield '=' + path.parent.name
    if route.case_text and hits:
        by_route, _ = snapshots()
        yield from by_route[route]


def snapshot_matches(routes):
    """Read each expected file once for all text routes and, if needed, the checker."""
    texts = {route: {m.expand(template) for template in route.case_text for m in hits}
             for route, hits in routes if route.case_text}
    diagnostics = any(route.case_select is checker_diagnostics for route, _ in routes)
    by_route, by_code = {route: [] for route in texts}, {}
    for path in (ROOT / 'tests/cases').glob('*/*/expected*.txt'):
        snapshot = path.read_text(errors='replace')
        for route, needles in texts.items():
            if any(text in snapshot for text in needles):
                by_route[route].append('=' + path.parent.name)
        if diagnostics:
            for code in re.findall(r'(?:error|warning)\[([a-z][a-z0-9-]*)\]', snapshot):
                # One path per report: the checker counts both reports and distinct cases.
                by_code.setdefault(code, []).append(path)
    return by_route, by_code


def main_cases(changed, *, full=False):
    """The case-name filters main's lane of a case mode adds: the routed cases of each route that leaves that
    mode to main (its `hand`), keyed by the mode; with `full`, every such route's, whatever changed."""
    modes = {}
    routes = [(route, None) for route in ROUTES] if full else matches(changed)
    snapshots = cache(partial(snapshot_matches, routes))
    for route, hits in routes:
        for mode in route.hand & ROUTED_MODES:
            modes.setdefault(mode, set()).update(routed_cases(route, hits, snapshots))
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

def python_step(folder):
    return 'selfhost-units' if folder == 'tools/selfhost' else 'py-' + Path(folder).name


PYTHON_ONLY = {python_step(folder): folder for folder in python_suites(None, full=True)}
NATIVE_STEPS = {
    'compiler-build', 'compiler-check', 'compiler-tests', 'playground', 'reuse', 'orders', 'record-cost', 'test-passes',
    'facts-witnesses', 'command-ratchet', 'cases', 'check', 'api', 'docs', 'cli-smoke', 'lsp', 'difftest',
    'core', 'probes', 'std-check', 'std-docs', 'std-pack-diff', 'value-fuzz', 'source-fuzz', 'mixed-fuzz', 'c-table-parity',
    *SUPPLEMENTAL, *TARGETS,
}
FAST_ONLY = sorted({
    *NATIVE_STEPS, *PYTHON_ONLY, *LINTS, 'private-refs', 'probe-c', 'cread-archive', 'runtime-conformance',
    'heavy-queue', 'selfhost',
})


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


def unpaired_snapshots(changed):
    """The changed cases with an expected-macos.txt that didn't change with their expected.txt."""
    return sorted(Path(path).parent.name for path in changed.paths
                  if re.fullmatch(r'tests/cases/[^/]+/[^/]+/expected\.txt', path)
                  and (mac := Path(path).with_name('expected-macos.txt')).as_posix() not in changed.paths
                  and (ROOT / path).is_file() and (ROOT / mac).is_file())


def declares(probe, kind):
    script = ROOT / 'tests/probes' / probe / 'probe.sh'
    return script.is_file() and f'\n# {kind}:' in script.read_text()


def darwin_probe(name):
    return declares(name, 'links-macos')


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


def paired_tests(folder, routes):
    """Narrow a tools suite only when every input that selected it has its own test module."""
    if folder not in (*GATE_PYTHON, 'tools/soundness'):
        return []
    tests = set()
    for route, hits in routes:
        if folder not in route.python:
            continue
        for hit in hits:
            path = Path(hit.string)
            if hit.string == 'tools/test.py':
                name = 'test_test_cli.py'
            elif path.parent != Path(folder) or path.suffix != '.py':
                return []
            elif path.name.startswith('test_'):
                name = path.name
            else:
                # A shared generator can have its own tests too. Pair only known standalone scripts.
                if folder == 'tools/soundness':
                    standalone = ('mixed', 'ordinary', 'run', 'source_fuzz', 'value_fuzz')
                    if path.stem not in standalone or not (ROOT / path).is_file():
                        return []
                name = 'test_' + path.name
            if not (ROOT / folder / name).is_file():
                return []
            tests.add(name)
    return sorted(tests)


def fast_compiler(modules, cases):
    # Estimate routing.run_tests before we have a compiler to list tests. Missing
    # module tests mean a whole-package run. Never narrow the actual selection.
    counts = [1 if (ROOT / module).is_file() else len(list((ROOT / module).glob('*.test.kova')))
              for module in modules or ()]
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
              cold=False, compiler_mode=None, no_darwin=None):
    """The steps `fast` runs for `changed`, and the routes behind them; `cold` runs the compiler's tests without the
    pass cache."""
    # The same snapshot serves every pass, and most plans need no case catalogue at all.
    catalogue = cache(partial(case_paths, ROOT))
    routes = matches(changed)
    snapshots = cache(partial(snapshot_matches, routes))
    case_notes = []
    routed, touched, probes, extra, hand = [], set(), [], {}, {}
    for route, hits in routes:
        if route.why == 'case':
            # A case removed whole has nothing left to run; one whose directory is left, its snapshot gone, is still
            # selected, and the runner fails on a name that selects nothing.
            live = [m for m in hits if (ROOT / m[0]).is_dir() or m[1] in catalogue()]
            touched.update(routed_cases(route, live, snapshots))
        else:
            routed.extend(routed_cases(route, hits, snapshots))
            if route.case_select:
                routed.extend('=' + name for name in route.case_select(changed, hits, snapshots, case_notes))
        for template in route.probes:
            probes += [m.expand(template) for m in hits]
        for check in route.fast:
            extra.setdefault(check, reason(route, hits))
        for check in route.hand:  # in the plan with --only of its step
            (extra if only == check.split()[0] else hand).setdefault(check, reason(route, hits))
    touched_filters = frozenset(f for f in filters if f).union('=' + name for name in touched)
    routed_filters = touched_filters.union(c for c in routed if c)
    cases = frozenset(filters) if update else routed_filters

    @cache
    def names_for(parts):
        return select(catalogue(), parts)

    probes = sorted(p for p in set(probes) if routable_probe(p)) if only in (None, 'probes') else []
    heavy = queued('test')
    steps = []
    dev = str(fast_kova(scratch))
    # In HAND's order: a route's checks are a set. A case mode this machine's lane lacks can't run here at all.
    lacks = {mode: HOST_PASSES['cases'].target for mode in SUPPLEMENTAL if HOST_PASSES and mode not in HOST_PASSES}
    notes = list(dict.fromkeys(
        f'not run: {what}: {where}; ' + (f"{lacks[step]}'s lane has no such pass" if step in lacks
                                         else f'--only {step} runs {here} here')
        for check, (what, where, step, here) in HAND.items()
        if check in hand and only is None and not (check in RUN_WHOLE and check in extra)))

    if not update and only in (None, 'cases', 'check'):
        notes.extend(case_notes)
    if only in (None, 'cases') and (unpaired := unpaired_snapshots(changed)):
        notes.append(f'expected.txt changed but not expected-macos.txt, which only a Mac checks: {", ".join(unpaired)}')
    if only is None and ('compiler-tests' in extra or 'tools/selfhost/cases-ratchet.tsv' in changed.paths):
        notes.append("not run: broad compiler checks: main's compiler-package lane runs the command comparison and "
                     'inventory sweep and all package tests; use --only command-ratchet or --only compiler-tests')
    wants_ratchet = only == 'command-ratchet'
    if wants_ratchet and not X86_LINUX:
        raise ValueError("command-ratchet: its recorded results are x86-64 Linux's")

    def selected(name):
        return only == name or (only is None and name in extra)

    def add(name, why, argv=None, run=None, cwd=ROOT, passing=(0,), prepare=None, validate=None, env=None, after=(), threaded=False):
        # Prerequisites are planned from the selected checks below.
        if (only in (None, name) or name == 'compiler-build'
                or (only == 'cases' and not update and name == 'selfhost-units')
                or (only == 'selfhost' and name in ('selfhost-units', 'compiler-tests'))):
            assert name in FAST_ONLY, f"fast --only cannot select {name}"
            steps.append(Step(name, why, argv, run, cwd, passing, prepare, validate, after=after, env=env, threaded=threaded))

    def host_pass(name, why, case_pass, where, names, report, *flags, prepare=None):
        """The step `name`: `case_pass` of this machine's lane over `names` in `where`, judged against its exceptions."""
        add(name, why, [*queued('cases'), sys.executable, '-B', CHECK_RUNNER, dev, str(where), *case_pass.flags, *flags,
                        f'--jobs={CASE_JOBS}', f'--report={report}'],
            passing=(0, 1, 125), prepare=prepare,  # a failed or declined case is the target lane's to judge
            validate=partial(target_verdict, case_pass.name, report, names, (), qemu=False))

    if snapshot_checks and changed.paths:
        # The changed files; main's python-tests lane scans every file. A change to the rules scans every file here too.
        n = len(changed.paths)
        if 'tools/private_refs.py' in changed.paths or n > PRIVATE_REFS_PATHS:
            why, paths = 'all files in the snapshot', []
        else:
            why, paths = f'{n} changed file{"s" * (n != 1)}', ['--', *changed.paths]
        add('private-refs', why, [sys.executable, '-B', str(ROOT / 'tools/private_refs.py'), '--strict', *paths])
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
        # This machine's alone, and the browser's after a change to its own files; by hand the other targets too (HAND).
        browser = only == 'runtime-conformance' or any(re.match(BROWSER_RUNTIME, path) for path in changed.paths)
        targets = ['host', *(['aarch64-linux-musl', 'aarch64-macos'] if only == 'runtime-conformance' else []),
                   *(['browser-wasm'] if browser else [])]
        add('runtime-conformance', extra.get('runtime-conformance', '--only=runtime-conformance'),
            [sys.executable, '-B', str(ROOT / 'tools/runtime_conformance.py'), *targets])
    # kova check: the changed and routed cases; after a change to the case runner, or with --only check, a sample of
    # every subject too.
    sample_check = only == 'check' or (only is None and 'check sample' in extra)
    check_names = names_for(routed_filters) if cases and 'check' in extra and only is None else set()
    wants_check = bool(check_names) or sample_check
    wants_docs = 'docs' in extra or only == 'docs'
    wants_cli = selected('cli-smoke')
    wants_fuzz = selected('value-fuzz')
    wants_std = 'std-check' in extra and only in (None, 'std-check')
    core_change = any(re.match(CORE_SOURCE, path) for path in changed.paths)
    core_sections = routed_sections(changed.paths, shared_change=core_change) if only in (None, 'core') else ()
    suites = {PYTHON_ONLY[only]: [f'--only={only}']} if only in PYTHON_ONLY else python_suites(changed)
    selfhost_units = suites.pop('tools/selfhost', [])
    if selfhost_units or only == 'selfhost':
        add('selfhost-units', (selfhost_units or ['--only=selfhost'])[0],
            batch.UNITTESTS, cwd=ROOT / 'tools/selfhost')
    if not X86_LINUX:
        wanted = (('core', 'core', core_sections), ('cli-smoke', 'cli-smoke', wants_cli),
                  ('heavy-queue', 'heavy-queue', 'heavy-queue' in extra or only == 'heavy-queue'),
                  ('probes', 'probes', probes),
                  (', '.join(python_step(folder) for folder in suites), 'python', suites))
        notes += [f'not run: {names}: {X86_LINUX_STEPS[key]}; main checks it' for names, key, on in wanted if on]
        core_sections, wants_cli, suites = (), False, {}
    for folder, whys in suites.items():
        modules = [] if only else paired_tests(folder, routes)
        add(python_step(folder), whys[0], [*batch.UNITTESTS, *modules], cwd=ROOT / folder,
            env={HEAVY_QUEUE_TEST: 'routed'})
    supplemental = [mode for mode in SUPPLEMENTAL if (only is None and mode in extra) or only == mode]
    if HOST_PASSES and (lacking := [mode for mode in supplemental if mode not in HOST_PASSES]):
        notes.append(f'not run: {", ".join(lacking)}: {HOST_PASSES["cases"].target}\'s lane has no such pass; '
                     'main runs it on x86-64 Linux')
        supplemental = [mode for mode in supplemental if mode in HOST_PASSES]
    scoped_paths = {}
    if cases and supplemental:
        paths = catalogue()
        scoped_paths = {name: paths[name] for name in names_for(routed_filters) if not diagnostic_only(paths[name])}
    # Pick the cross passes before probe discovery, but run them after the host passes.
    cross_passes = []
    for target in TARGETS:
        if only not in (None, target):
            continue
        case_pass = PASSES[target]
        qemu = target == 'linux-arm64'
        sampled = False
        if why := extra.get(f'{target} corpus'):
            names = None
        elif selected(target):
            why = extra.get(target) or extra.get(f'{target} cases') or f'--only={target}'
            sampled = True
            paths = catalogue()
            picked = pass_sample(case_pass, paths, qemu=qemu)
            names = sorted((picked & paths.keys()) | names_for(routed_filters))
        elif (why := extra.get(f'{target} cases')) and (touched or filters):
            names = sorted(names_for(touched_filters))
        else:
            continue
        if names != []:
            scope = 'every case' if names is None else ', '.join(names)
            cross_passes.append((case_pass, names, qemu, sampled, f'{why}: {scope}'))
    ordinary_cases = cases and only in (None, 'cases')
    compare = selected('selfhost')
    package_tests = only == 'compiler-tests' or (only in (None, 'selfhost') and 'compiler-tests' in extra)
    kova_steps = package_tests or compare or only == 'compiler-build'
    if selected('facts-witnesses'):
        add('facts-witnesses', extra.get('facts-witnesses', '--only=facts-witnesses'),
            [sys.executable, '-B', 'tools/facts_check.py', 'witnesses', dev, str(scratch / 'facts-witnesses')])
    c_table = selected('c-table-parity')
    cross_probes = {name for name in probes if darwin_probe(name)}
    if no_darwin and cross_probes:
        notes.append(f'not run: probes {", ".join(sorted(cross_probes))}: {no_darwin}')
        probes = sorted(set(probes) - cross_probes)
    emscripten = {name for name in probes if declares(name, 'emscripten')}
    if emscripten and shutil.which('emcc') is None:
        notes.append(f'not run: probes {", ".join(sorted(emscripten))}: no Emscripten on the PATH')
        probes = sorted(set(probes) - emscripten)
    if 'c-library-linkers' in probes:
        notes.append('not run: external Zig interoperability requires a separate zig_interop dispatch')
    probe_tools = set()
    if probes and X86_LINUX:
        runner = load_probe_runner()
        expanded = runner.discover(ROOT / 'tests/probes', ','.join(probes), tier='full')
        unrun = runner.platform_skips(expanded)
        notes.extend(f'not run: probe {p.name}: {why}' for p, why in unrun.items())
        probe_tools = runner.required_tools(expanded, unrun)
    probe_fixture = 'kova-threads' in probe_tools
    cross_cases = set()
    case_count = len(scoped_paths) * len(supplemental)
    if ordinary_cases and X86_LINUX:
        # Supplemental passes leave explicit cross builds to the ordinary pass.
        paths = catalogue()
        selected_cases = names_for(cases)
        cross_cases = {name for name in selected_cases if darwin_case(paths[name])}
        if no_darwin and cross_cases:
            notes.append(f'not run: cases {", ".join(sorted(cross_cases))}: {no_darwin}')
            selected_cases = selected_cases - cross_cases
            ordinary_cases = bool(selected_cases)
            cases = frozenset('=' + name for name in selected_cases)
        case_count += len(selected_cases)
    target_compiler = str(scratch / 'bootstrap/target/bin/kova') if X86_LINUX and not no_darwin else dev
    case_compiler = target_compiler if cross_cases else dev
    probe_compiler = target_compiler if cross_probes else dev
    if wants_ratchet:
        command_count = len(command_ratchet(ROOT))
        if not command_count:
            raise ValueError('empty command ratchet')
        assets = Path(dev).with_name('kova-runtime')
        add('command-ratchet', f'{command_count} ratcheted checks and check crash coverage',
            [sys.executable, '-B', 'tools/selfhost/cases_runner.py', dev, '--scratch', str(scratch)], env={
                'KOVA_SELFHOST_STD_SOURCE': str(ROOT / 'lib/std'),
                'KOVA_SELFHOST_STD_PREFIX': str(assets / 'std-prefix.image'),
            })
    if c_table:
        add('c-table-parity', 'C tables, include receipts and target check against reviewed vectors',
            [*heavy, sys.executable, '-B', 'tools/selfhost/c_table_parity.py', str(scratch / 'c-table'), dev],
            validate=partial(table_verdict, host_target()))
    if 'cread-archive' in extra or only == 'cread-archive':
        add('cread-archive', extra.get('cread-archive', '--only=cread-archive'),
            [*heavy, sys.executable, '-B', 'tools/check_cread_archive.py', str(scratch)])
    modules = []
    if selected('compiler-check'):
        # Development builds only warn, and don't read every test body.
        add('compiler-check', extra.get('compiler-check', '--only=compiler-check'),
            [*heavy, dev, 'check', '--release', '.'])
    if kova_steps:
        package, output = COMPILER_SCRATCH / 'compiler', COMPILER_SCRATCH / 'compiler-out'
        # What an earlier run kept of the package would leave most of the new compiler's work undone.
        tool_env = package_environment(ROOT) | {'KOVA_INTERNAL_REUSE': 'off'}
        # A development build may rewrite its inputs, so it and the tests check a copy, in the same place each run:
        # the compiler's caches reuse the objects of its C and the passes of unchanged tests. A
        # rewrite of the copy fails the step: the compiler stays a fixed point of its own development build.
        # Share bootstrap's candidate budget. The ratchet takes its own cases token.
        candidate = queued('candidate')
        add('compiler-build', 'development build of the formatter',
            [*candidate, dev, 'build', f'--out-dir={output}', str(package / 'cmd/kova_format')],
            prepare=partial(mirror, ROOT, package), env=tool_env,
            validate=lambda _: rewritten(ROOT, package))
        if package_tests:
            modules = test_modules(changed.paths) if only is None else None
        if modules != []:
            flags = ['--no-cache'] if cold else []
            argv = ([sys.executable, '-B', str(ROOT / 'tools/selfhost/routing.py'), dev, str(package), *modules, *flags]
                    if modules else [dev, 'test', *flags, str(package)])
            add('compiler-tests', extra.get('compiler-tests', '--only=compiler-tests'), [*candidate, *argv],
                after=('compiler-build',), env=tool_env, validate=lambda _: rewritten(ROOT, package))
        if compare:
            add('selfhost', extra.get('selfhost', '--only=selfhost'),
                [sys.executable, '-B', str(ROOT / 'tools/selfhost/formatter_smoke.py'),
                 '--formatter', str(output / 'kova_format'), '--scratch', str(scratch)], after=('compiler-build',))
    if wants_std:
        # The compiler checks all of std together, including users of changed modules.
        add('std-check', extra['std-check'],
            [*heavy, dev, 'check', '--release', '--std=lib/std', 'lib/std'])
    if selected('std-docs'):
        add('std-docs', extra.get('std-docs', '--only=std-docs'),
            [*heavy, dev, 'doc', '--lint'], cwd=ROOT / 'lib/std')
    if ordinary_cases:
        import check_cases
        ordinary_dir = scratch / 'ordinary-cases'
        ordinary_report = scratch / 'cases.jsonl'
        paths = catalogue()
        ordinary = {name: paths[name] for name in names_for(cases)}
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

        # In a copy: under the repository, `kova doc` reads the compiler's package too.
        why, prepare = 'cases: ' + ', '.join(sorted(cases)), None if update else stage_ordinary
        if 'cases' in HOST_PASSES:
            host_pass('cases', why, HOST_PASSES['cases'], ordinary_dir, sorted(ordinary), ordinary_report, *flags,
                      prepare=prepare)
        else:
            add('cases', why,
                [*queued('cases'), sys.executable, '-B', CHECK_RUNNER, case_compiler, str(ordinary_dir),
                 '--mode=ordinary', *flags, f'--jobs={CASE_JOBS}', f'--report={ordinary_report}'],
                prepare=prepare,
                validate=partial(check_cases.validate, ordinary_report, ordinary, mode='ordinary'))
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
            import check_cases
            add(mode, why, [*heavy, sys.executable, '-B', CHECK_RUNNER, dev, str(scoped_dir),
                            f'--mode={mode}', f'--jobs={CASE_JOBS}', f'--report={report}'],
                prepare=stage, validate=partial(check_cases.validate, report, scoped_paths, mode=mode))
    for case_pass, names, qemu, sampled, why in cross_passes:
        target = case_pass.name
        target_env = run_env(target)
        if target_env is None:
            # Never a pass: the line says the lane didn't run.
            def not_run(emulator=TARGETS[target].split()[0]):
                return True, f'not run: no {emulator} on the PATH'
            add(target, why, run=not_run)
            continue
        case_count += len(names) if names is not None else len(catalogue())
        report = scratch / (target + '.jsonl')
        where = Path('tests/cases') if names is None else scratch / (target + '-cases')

        def stage(names=names, where=where):
            if names is not None and not where.exists():
                stage_cases(catalogue(), where, names)

        add(target, why, [*queued('cases'), sys.executable, '-B', CHECK_RUNNER,
                          dev, str(where), *case_pass.flags,
                          f'--jobs={CASE_JOBS}', f'--report={report}'],
            passing=(0, 1), prepare=stage, env=target_env,
            validate=partial(target_verdict, target, report, names, missing_cross_c_tools(target),
                             python_runner=True, qemu=qemu, sampled=sampled))
    if selected('reuse'):
        if reuse_lanes():
            # The native target lanes and --only run the full three-command matrix.
            modes = REUSE_QUICK if only else ('receipts', 'directed', 'arriving-tests', '--commands=check,build')
            add('reuse', extra.get('reuse', '--only=reuse'), [*heavy, sys.executable, '-B', str(REUSE), dev, *modes],
                validate=lambda lines: [error] if (error := require(lines, 'reuse: passed')) else [])
        elif only == 'reuse':
            notes.append('not run: reuse: no command reuses a store yet (USED_BY in tools/incremental/reuse.py)')
    if selected('orders'):
        add('orders', extra.get('orders', '--only=orders'), [*heavy, sys.executable, '-B', str(ORDERS), dev, *ORDERS_QUICK],
            validate=lambda lines: [error] if (error := require(lines, 'orders: passed')) else [])
    if selected('record-cost'):
        add('record-cost', extra.get('record-cost', '--only=record-cost'), [*heavy, sys.executable, '-B', str(RECORD_COST), dev],
            validate=lambda lines: [error] if (error := require(lines, 'record-cost: passed')) else [])
    if selected('test-passes'):
        add('test-passes', extra.get('test-passes', '--only=test-passes'), [*heavy, sys.executable, '-B', str(TEST_PASSES), dev],
            validate=lambda lines: [error] if (error := require(lines, 'test-passes: passed')) else [])
    if selected('playground'):
        add('playground', extra.get('playground', '--only=playground'),
            [*heavy, sys.executable, '-B', str(ROOT / 'tools/playground/stage.py'), dev])
    if selected('api'):
        add('api', extra.get('api', '--only=api'), run=partial(check_api, Path(dev)))
    if core_sections:
        add('core', 'sections: ' + ', '.join(core_sections),
            [*heavy, sys.executable, '-B', 'tools/core_check.py', dev, str(scratch / 'core'), '--own-llvm',
             '--sections', ','.join(core_sections), '--jobs', '3'])
    if wants_docs and only in (None, 'docs'):
        add('docs', extra.get('docs', '--only=docs'),
            [*heavy, 'bash', '-ec', 'python3 -B tools/check_docs_integration.py "$1"; python3 -B tools/check_docs.py "$1"',
             'docs', dev])
    if selected('lsp'):
        add('lsp', extra.get('lsp', '--only=lsp'),
            [*heavy, sys.executable, '-B', 'tools/lsp/sessions.py', dev],
            validate=lambda lines: [error] if (error := require(lines, 'lsp: 2 sessions passed from seed 0')) else [])
    if wants_cli:
        add('cli-smoke', extra.get('cli-smoke', '--only=cli-smoke'),
            [*heavy, sys.executable, '-B', 'tools/cli_smoke.py', dev, str(scratch / 'cli-smoke')])
    if 'difftest' in extra or only == 'difftest':
        add('difftest', extra.get('difftest', '--only=difftest'),
            [*heavy, sys.executable, '-B', 'tools/difftest.py', dev, '--seeds=0..127',
             f'--output={scratch / "difftest/failures"}'],
            validate=lambda lines: [error] if (error := require(lines, DIFFTEST)) else [])
    if wants_fuzz:
        # Exit 2: only declines the decline set records.
        add('value-fuzz', extra.get('value-fuzz', '--only=value-fuzz'),
            [*heavy, sys.executable, '-B', str(ROOT / 'tools/soundness/value_fuzz.py'), 'run',
             '--seeds', FAST_VALUE_SEEDS, '-j', str(FAST_VALUE_JOBS), '--kova', dev,
             '--out', str(scratch / 'value-fuzz')], passing=(0, 2))
    if selected('source-fuzz'):
        add('source-fuzz', extra.get('source-fuzz', '--only=source-fuzz'),
            [*heavy, sys.executable, '-B', str(ROOT / 'tools/soundness/source_fuzz.py'), '--count', str(FAST_SOURCE_COUNT),
             '-j', '4', '--kova', dev, '--out', str(scratch / 'source-fuzz')],
            validate=lambda lines: source_fuzz(lines, 0, FAST_SOURCE_COUNT))
    if selected('mixed-fuzz'):
        add('mixed-fuzz', extra.get('mixed-fuzz', '--only=mixed-fuzz'),
            [*heavy, sys.executable, '-B', str(ROOT / 'tools/soundness/mixed.py'), 'run', *FAST_MIXED, '-j', '4',
             '--kova', dev, '--out', str(scratch / 'mixed-fuzz')],
            validate=lambda lines: [error] if (error := require(lines, MIXED)) else [])
    if probes and X86_LINUX:
        timings = scratch / 'probes.tsv'
        add('probes', 'probes: ' + ', '.join(probes),
            [*heavy, sys.executable, '-B', 'tests/probes/run.py', f'--timings={timings}', probe_compiler,
             '--filter=' + ','.join(probes), '--tier=full'], threaded=probe_fixture,
            validate=partial(probe_receipts, timings=timings, names=[p.name for p in expanded],
                             skipped=frozenset(p.name for p in unrun)))
    if wants_check:
        # main's kova-check lane checks every case.
        # A sample is picked when the step starts: reading every case's sources takes about a second.
        paths = catalogue()
        where = scratch / 'check-cases'
        report = scratch / 'check.jsonl'
        check_paths = {}

        def stage():
            if not where.exists():
                names = check_names
                if sample_check:
                    picked = target_sample(paths.keys(), paths, CHECK_SAMPLE_PER_SUBJECT)
                    names = (picked & paths.keys()) | names_for(routed_filters)
                check_paths.update((name, paths[name]) for name in names)
                stage_cases(paths, where, sorted(check_paths))

        scope = (': a sample of each subject, and the changed and routed cases' if sample_check
                 else ': ' + ', '.join(sorted(check_names)))
        import check_cases
        add('check', (extra.get('check') or extra.get('check sample') or '--only=check') + scope,
            [*queued('cases'), sys.executable, '-B', CHECK_RUNNER, dev, str(where), '--mode=check',
             f'--jobs={CASE_JOBS}', f'--report={report}'], prepare=stage,
            validate=partial(check_cases.validate, report, check_paths))
    if only == 'std-pack-diff' or (only is None and 'std-pack-diff' in extra):
        pack_report, pack_where = scratch / 'std-pack-diff.jsonl', scratch / 'std-pack-diff-cases'
        pack_cases = {name: path for name, path in catalogue().items() if name in PACK_SAMPLE}

        def stage_packs():
            stage_cases(pack_cases, pack_where, sorted(pack_cases))

        add('std-pack-diff', extra.get('std-pack-diff', '--only=std-pack-diff') + ': ' + ', '.join(sorted(pack_cases)),
            [*queued('cases'), sys.executable, '-B', CHECK_RUNNER, dev, str(pack_where), '--mode=check',
             f'--jobs={CASE_JOBS}', f'--report={pack_report}'], prepare=stage_packs,
            env={'KOVA_INTERNAL_STD_PACK_DIFF': '1'},
            validate=partial(pack_verdict, pack_report, pack_cases, dev, scratch / 'std-pack-diff.log'))
    if only in SUPPLEMENTAL and not scoped_paths:
        notes.append('no executable cases routed; rerun this command with --filter=CASE')
    if only == 'cases' and not cases and not cross_cases:
        notes.append('no cases: none changed or routed; rerun this command with --filter=CASE')
    elif not cases and only is None and any(route.why == 'library, runtime or vendored source' for route, _ in routes):
        notes.append('no cases routed: rerun this command with --filter=CASE')
    if only == 'probes' and not probes and not cross_probes:
        notes.append('no native probes routed: no remaining probe has changed files')
    if only == 'core' and not core_sections:
        notes.append('no core sections routed by changed paths')
    if only == 'std-check' and 'std-check' not in extra:
        notes.append('no changed standard library sources to check')
    if needs_bootstrap(steps):
        if not X86_LINUX:
            compiler_mode, mode_reason = 'development', 'the one mode of this machine\'s bootstrap'
        elif compiler_mode:
            mode_reason = '--compiler-mode'
        elif wants_ratchet:
            compiler_mode, mode_reason = 'release', 'command comparison and whole-corpus crash checks'
        elif only == 'record-cost':
            compiler_mode, mode_reason = 'release', 'its limits are for a release build'
        else:
            compiler_mode, mode_reason = fast_compiler(modules, case_count)
        notes.append(f'{compiler_mode} compiler: {mode_reason}')
        if compiler_mode != 'release' and any(step.name == 'record-cost' for step in steps):
            steps = [step for step in steps if step.name != 'record-cost']
            notes.append('not run: record-cost: its limits are for a release build of the compiler; --only record-cost makes one')
    return routes, steps, notes, compiler_mode


def fast_kova(scratch):
    """The compiler `fast` tests: x86-64 Linux's first generation, elsewhere the whole install dev_compiler.py makes."""
    return scratch / ('bootstrap/dev/bin/kova' if X86_LINUX else 'bootstrap/bin/kova')


def package_environment(root):
    compiler_env = cread.compiler_env(root, host_target(), env=os.environ)
    if X86_LINUX:  # The bootstrap already verified the entry. Don't repair it mid-run.
        compiler_env['GIT_ALLOW_PROTOCOL'] = 'none'
    return cread.tool_env(compiler_env)


def mirror(root, target):
    """Make `target` a copy of `root`'s compiler package, keeping the kova-out folder `target` has and the files' times."""
    if target.exists():
        for entry in target.iterdir():
            if entry.name != 'kova-out':
                shutil.rmtree(entry) if entry.is_dir() and not entry.is_symlink() else entry.unlink()
    compiler_package.copy(root, target)


def rewritten(root, target):
    """A failure naming the sources a development build rewrote in `target`, a mirror of `root`'s compiler package:
    committed code the formatter would change, which every development build of the checkout rewrites in place."""
    def files(base, entries):
        found = (p for entry in entries for p in (entry, *entry.rglob('*')) if p.is_file())
        return {p.relative_to(base) for p in found}

    before = files(root, (root / name for name in compiler_package.PARTS))
    after = files(target, (entry for entry in target.iterdir() if entry.name != 'kova-out'))
    changed = {p for p in before & after if (root / p).read_bytes() != (target / p).read_bytes()}
    names = sorted(map(str, changed | (before ^ after)))
    if names:
        return [f'a development build rewrites {len(names)} committed file{"s" * (len(names) != 1)} '
                f'(commit what `kova check` writes at the repository root): {", ".join(names)}']
    return []


def queued(token):
    """A command's prefix to take a heavy.sh `token` on a shared host (SHARED_HOST); on another Linux, the delegated
    cgroup scope heavy.sh would give; else none."""
    return [HEAVY, token, '--'] if SHARED_HOST else DELEGATED


def target_verdict(target, report, names, missing, lines, qemu=True, python_runner=False, sampled=False):
    """Judge the selected cases, including the cross runner's action counts and prerequisites."""
    if not report.is_file():
        return [f'{target}: the case runner wrote no report']
    if python_runner:
        import check_cases
        paths = case_paths(ROOT)
        selected = paths if names is None else {name: paths[name] for name in names}
        if errors := check_cases.validate(report, selected, lines, 'written-static', target):
            return errors
    judged = io.StringIO()
    failed = target_check(target, report, qemu=qemu, scope=names, sampled=sampled, missing=missing, out=judged)
    lines = judged.getvalue().splitlines()
    print(''.join(f'  {line}\n' for line in lines if not line.startswith('FAIL')), end='', flush=True)
    return [line for line in lines if failed and line.startswith('FAIL')] or (['FAIL ' + lines[0]] if failed else [])


def pack_verdict(report, paths, kova, log, lines):
    """What `full`'s std-pack-diff judges, over these cases: packs that were used, and told alike."""
    import check_cases
    import chunks
    import verdicts
    failures = check_cases.validate(report, paths, lines, pack_compiler=kova)
    if failures:
        return failures
    with log.open(errors='replace') as matched:  # `lines` holds only the summary's
        return verdicts.pack_diff(matched, chunks.case_rows(report, paths), [])


def check_api(kova):
    env = verify_switch.runtime(ROOT, kova.with_name('kova-runtime').resolve().parents[1])
    ran = subprocess.run([kova, 'doc', '--list'], cwd=ROOT / 'lib/std', text=True, env=os.environ | env,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if ran.returncode == 0 and ran.stdout == (ROOT / 'lib/std/API.txt').read_text():
        return True, 'API.txt: current'
    return False, ('API.txt: stale; from the repository root, after python3 tools/dev_compiler.py: '
                   '(cd lib/std && ../../kova-out/compiler/bin/kova doc --list > API.txt)')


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
    """A step's command without heavy.sh's token, which every step takes."""
    if step.run:
        return f'in-process {run_name(step)}'
    if step.argv == batch.UNITTESTS:
        return f'unittest in {step.cwd.relative_to(ROOT)}'
    if step.argv[0] == sys.executable:
        script = str((ROOT / step.argv[2]).relative_to(ROOT))  # absolute or relative to the checkout
        if '--' in step.argv:  # a check of the changed files: the reason names them
            return shlex.join([script, *step.argv[3:step.argv.index('--')]])
        return shlex.join([script, *step.argv[3:]])
    argv = [str(a) for a in step.argv]
    argv = argv[3:] if argv[0] == HEAVY else argv
    if argv[0] == sys.executable:
        argv = [str(Path(a).relative_to(ROOT)) if a.startswith(f'{ROOT}/') else a for a in argv[2:]]
    return shlex.join(argv)


def run_name(step):
    return getattr(step.run, 'func', step.run).__name__


def tally(lines):
    """A step's summary lines in a few words: what passed of what ran; None if they don't say."""
    text = '\n'.join(lines)
    for pattern, render in (
            # target_verdict already printed the judged counts. Raw outcomes include missing tools as declines.
            (r'\S+ outcomes:', lambda m: None),
            (r'cases: (\d+)(?: of \d+)? cases?\b.*?, (\d+) failed', lambda m: f'{int(m[1]) - int(m[2])}/{m[1]}'),
            (r'difftest: (\d+) seeds', lambda m: f'{m[1]} seeds'),
            (r'value-fuzz: generator \S+, seeds \S+: (\d+) programs, (\d+) passed, (\d+) declined',
             lambda m: f'{m[2]} passed, {m[3]} known declines of {m[1]}'),
            (r'source-fuzz: seeds \S+: (\d+) passed', lambda m: f'{m[1]} files'),
            (r'mixed: seed \d+: (\d+) functions run', lambda m: f'{m[1]} functions'),
            # The docs step also runs Python fixtures; keep its corpus block count.
            (r'check_docs: \d+ files, (\d+) blocks checked, 0 failed', lambda m: f'{m[1]} blocks'),
            (r'checker-size: (.*?);', lambda m: m[1]),
            (r'record-cost: .*: (lower the limit) to', lambda m: m[1]),
            (r'Ran (\d+) tests? in', lambda m: f'{m[1]} tests')):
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
                   if arg == CHECK_RUNNER), None)
    env = index_env if step.name == 'private-refs' else os.environ | (step.env or {})
    with log.open('w') as out:
        ran = commands.call(step.argv, cwd=step.cwd, stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT, env=env)
    if ran is None:
        return None
    rc, cpu = ran
    lines = log.read_text(errors='replace').splitlines()
    picked = [line.strip() for line in lines if SUMMARY.match(line)]
    summary = (picked or lines or [''])[-1].strip()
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
    used = cpu - initial_cpu
    warning = ' · over 1.5× the usual 100 CPU-s budget' if used > 150 else ''
    return (f'{time.monotonic() - started:.1f}s (cpu {used:.1f}s, peak RSS {rss:.0f} MiB, '
            f'queue {queue_seconds(scratch / "queue.log"):.2f}s){warning}')


def needs_bootstrap(steps):
    return any(step.name in NATIVE_STEPS for step in steps)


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
    on_failure = []
    if bootstrap:
        out = scratch / 'bootstrap'
        head = commit('HEAD')
        identity = head if git('rev-parse', head + '^{tree}').strip() == source else f'tree:{source} (HEAD={head})'
        before = time.monotonic()
        threaded = any(step.threaded for step in steps)
        dev_compiler.provision()
        mode = 'hosted' if sys.platform == 'linux' and not X86_LINUX else 'fast'
        binary, env = verify_switch.bootstrap(ROOT, out, identity, mode=mode, queue_log=queue_log,
                                              compiler_mode=compiler_mode, threaded=threaded, on_failure=on_failure)
        prefix = Path(env['KOVA_SELFHOST_RUNTIME_BIN']).parent
        if not X86_LINUX:
            (out / 'bin').symlink_to(os.path.relpath(binary.parent, out))
        bootstrap_seconds = time.monotonic() - before
        expected = verify_switch.digest(binary)
        assets = verify_switch.assets(binary)
        if threaded:
            fixture_digest = verify_switch.threaded_digest(binary)
            notes.append(f'threaded compiler: kova-threads sha256={fixture_digest} source={identity}')

        def check_runtime():
            if (not binary.with_name('kova-runtime').samefile(prefix / 'bin/kova-runtime')
                    or assets != verify_switch.assets(binary) or env != verify_switch.runtime(ROOT, prefix)):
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
        for step in steps:
            if step.name in NATIVE_STEPS:
                step.env = (step.env or {}) | (target_env if step in cross else env)
                if step.name == 'probes':
                    step.env.update(KOVA_PROBE_RELEASE=str(target_binary if step in cross else binary),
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
    if failed and failed.name in NATIVE_STEPS:
        for confirm in on_failure:
            try:
                note = confirm()
            except (ValueError, OSError, subprocess.CalledProcessError) as exc:
                note = f'Could not confirm the incremental compiler: {exc}'
            notes.append(note)
            if not verbose:
                print(note)
    elapsed = cost(start, scratch)
    if failed:
        log = scratch / f'{failed.name}.log'
        if failed.name == 'private-refs':
            print(log.read_text(errors='replace'), end='')  # its findings, whole
        else:
            if not verbose:
                print(f'FAIL {failed.name}{f" (exit {failed.rc})" if failed.rc is not None else ""}  log: {log}')
            print(''.join(f'  {line}\n' for line in excerpt(log, 40 if verbose else 30, pick=None)), end='')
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
            what = show(step.argv) if step.argv else f'in-process {run_name(step)}'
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
    # Preserve Git's stat data so add needn't hash every unchanged file. Never
    # carry over flags that can hide edits, or depend on a shared index file.
    index = scratch / 'index'
    source, *shared = git('rev-parse', '--path-format=absolute', '--git-path', 'index', '--shared-index-path').splitlines()
    if not shared and Path(source).is_file():
        shutil.copy2(source, index)
        flags = subprocess.check_output(['git', 'ls-files', '-v', '-f', '-z'], cwd=ROOT, env=env)
        if any(entry and not entry.startswith(b'H ') for entry in flags.split(b'\0')):
            index.unlink()
    else:
        index.unlink(missing_ok=True)
    if not index.exists():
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


@contextmanager
def scratch_lock(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield fd
    finally:
        os.close(fd)


def prune_fast_logs(root):
    cutoff = time.time() - 24 * 3600
    for path in root.glob('kova-fast.*'):
        try:
            # Don't compete with a new run taking its lock just after mkdir.
            info = path.lstat()
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mtime >= cutoff:
                continue
            with scratch_lock(path) as fd:
                locked = os.fstat(fd)
                if not os.path.samestat(info, locked) or locked.st_uid != os.getuid() or locked.st_mtime >= cutoff:
                    continue
                # Older runs take no lock. They write a failure receipt, then remove the index last.
                with os.scandir(fd) as entries:
                    files = {entry.name: entry for entry in entries}
                receipt = files.pop('receipt.txt', None)
                if 'index' in files or 'IN-USE' in files or not receipt or not receipt.is_file(follow_symlinks=False):
                    continue
                if not os.path.samestat(locked, path.lstat()):
                    continue
                # Keep deletion relative to the directory we locked, even if its name is reused.
                for name, entry in files.items():
                    if entry.is_dir(follow_symlinks=False):
                        shutil.rmtree(name, dir_fd=fd)
                    else:
                        os.unlink(name, dir_fd=fd)
                os.unlink('receipt.txt', dir_fd=fd)
                if os.path.samestat(locked, path.lstat()):
                    path.rmdir()
        except OSError:  # Busy, inaccessible or already removed by another run.
            continue


@contextmanager
def fast_scratch(root):
    prune_fast_logs(root)
    scratch = Path(tempfile.mkdtemp(prefix='kova-fast.', dir=root))
    with scratch_lock(scratch):
        yield scratch


def fast(args):
    with fast_scratch(Path('/var/tmp')) as scratch:
        return run_fast(args, scratch)


def run_fast(args, scratch):
    start = time.monotonic(), usage()[0]
    plan = dict(filters=args.filter or (), only=args.only,
                snapshot_checks=True, update=args.update, cold=args.no_cache,
                compiler_mode=args.compiler_mode)
    keep_logs = False
    try:
        tree, env = worktree_tree(scratch)
        base = fast_base(args.base, tree)
        changed = changes(base, worktree=True, end=tree, env=env)
        routes, steps, notes, compiler_mode = fast_plan(
            changed, scratch=Path('<scratch>') if args.dry_run else scratch, **plan)
        # A cached verdict cannot attest to the actual builder, runtime or probe headers.
        cacheable = not (args.update or needs_bootstrap(steps)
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
            key = hashlib.sha256(json.dumps([tree, base, plan['filters'], plan['only']]).encode()).hexdigest()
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
    if only == 'compiler-package' and args.candidate:
        raise ValueError(f'{only} requires the development bootstrap')
    candidate_lane = tier == 'main' and args.candidate and only in batch.CANDIDATE_LANES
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
        raise ValueError('--shard needs a whole hosted x86-64 run')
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
    directory = root / tier / (sha + suffix)
    ref = f'refs/kova-test/{tier}-green'
    report = directory / 'REPORT.md'
    saved = directory / 'result'

    roles = {} if args.candidate else batch.development_roles(only)
    builder = seed_build.main_builder() if roles else None
    if roles:
        builder['darwin'] = os.environ.get('DARWIN_MANIFEST')

    def same_inputs(config):
        return config.get('builder') == builder and config.get('compiler') == roles.get('compiler')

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
            if shard:
                config['shard'] = shard
            if roles:
                config.update(roles, builder=builder)
            if args.candidate:
                config['compiler'] = str(candidate)
            if config['full'] and not only:
                config['lane_order'] = batch.timed_lane_order(batch.green_full_receipts(root))
            main = root / 'main' / sha
            # A whole `full` takes the lanes `main` already passed on this commit, planned the same.
            if tier == 'full' and not (only or args.branch or args.candidate) and (main / 'plan.json').is_file():
                if reuse := batch.reuse(config, main):
                    config['reuse'] = reuse
        return config, changed

    if args.dry_run:
        config, changed = prepare()
        batch.print_plan(config, changed, sha=sha, verbose=args.verbose)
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
            if left := batch.left_to_others(config):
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
    fast_parser = sub.add_parser('fast', help='checks for what changed in the working tree')
    fast_parser.add_argument('--base',
                             help='compare with the merge base of this ref (default: main; HEAD~1 if clean at main)')
    fast_parser.add_argument('--filter', type=options, metavar='CASE[,CASE...]',
                             help='add cases to those routed by the diff: ' + FILTER_FORMS)
    fast_parser.add_argument('--only', choices=FAST_ONLY, help='run this check alone')
    fast_parser.add_argument('--compiler-mode', choices=('development', 'release'),
                             help='override how fast builds the local compiler on x86-64 Linux, not what it builds')
    fast_parser.add_argument('--no-cache', action='store_true',
                             help="run the compiler's package tests without their pass cache, even where a receipt "
                                  'says this tree passed')
    # A single-dash multi-letter option would let argparse accept even bare -D.
    fast_parser.add_argument('-D', dest='update', choices=['update=true'], metavar='update=true',
                             help='regenerate snapshots for the explicit --filter with --only cases')
    main_parser = sub.add_parser('main', help='whole-corpus and diff-routed checks on a commit of main')
    full_parser = sub.add_parser('full', help='every lane on a commit of main')
    for tier, parser in [('main', main_parser), ('full', full_parser)]:
        parser.add_argument('--shard', choices=batch.SHARDS, help='one part of a hosted x86-64 run')
        source = parser.add_mutually_exclusive_group()
        source.add_argument('--at', metavar='SHA', help='commit to check (default: tip of main)')
        source.add_argument('--branch', metavar='REF', help='run every lane on this commit, which need not be on main')
        parser.add_argument('--only', choices=batch.available_lanes(tier), help='run this lane and its prerequisites')
        parser.add_argument('--candidate', type=Path, metavar='KOVA', help='test this installed kova on x86-64 Linux')
        parser.add_argument('--no-wait', action='store_true', help='exit 75 instead of waiting while another run holds the lock')
    for parser in (fast_parser, main_parser, full_parser):
        parser.add_argument('--dry-run', action='store_true', help='print the plan and why; run no checks')
        parser.add_argument('-v', '--verbose', action='store_true', help='show commands and detailed output')
    args = p.parse_args(argv)
    if args.command == 'fast':
        args.update = args.update is not None
        if args.update and not (args.only == 'cases' and args.filter):
            fast_parser.error('-Dupdate=true requires --only cases and --filter CASE[,CASE...]')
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
