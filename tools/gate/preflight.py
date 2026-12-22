"""Check the batch gate's host prerequisites before dispatch."""

from pathlib import Path
import re
import shutil
import subprocess
import sys

from chunks import CASE_SHARDS, development_group


BASE_TOOLS = '''ar as bash cat cc clang cp dd echo env false flock gcc git git-upload-pack head id
               ld ls mkdir mv nice nm printf pwd python3 readelf rm sh /bin/sh sleep sort
               systemctl systemd-run taskset timeout true yes'''.split()
SCRIPT_TOOLS = 'awk cut diff dirname grep mktemp realpath sed tail wc'.split()
PROBE_TOOLS = 'chmod cmp ln stat strace touch /bin/false'.split()
TLS_TOOLS = 'comm curl go gzip mkfifo od openssl paste seq sha256sum tar tr'.split()


BUILD_CHECKS = {'compiler-package', 'python-tests', 'check-docs', 'debug-units', 'release-units', 'test-slow', 'release-build', 'zig-fmt'}
# The target lanes run on their targets' machines, through tools/remote_run.py or in place on the target's own
# machine, and check the tools they need there (a probe skipped for a missing tool fails the lane): a run of one alone
# needs here only what starts its command.
TARGET_CHECKS = {'linux-arm64', 'linux-arm64-16k', 'macos-arm64'}
# The native suites also check what they build and run themselves, without the x86-64 Linux tool list.
# tests.yml uses the same set to select runners for a single lane.
EVERY_MACHINE = {'c-table-parity', 'fragment-cache', 'incremental', 'runtime-conformance', 'std-pack-build', 'std-pack',
                 'std-pack-diff', 'std-prefix-diff'}
ALONE = TARGET_CHECKS | EVERY_MACHINE
# GNU time and timeout, which each of a run's commands runs under: the system's on Linux, Homebrew's (g-prefixed)
# on macOS.
TIME, TIMEOUT = ('/usr/bin/time', 'timeout') if sys.platform == 'linux' else ('gtime', 'gtimeout')


# Every worker imports bootstrap and Darwin; this names the one other install it imports. package uses the prebuilt
# comparison pair, and suites the Zig-built compiler, only as core's LLVM oracle.
WORKER_EXTRA = {'package': 'zig-reference', 'checks': None, 'probes': None, 'suites': 'fixtures',
                **dict.fromkeys(CASE_SHARDS)}
# Importing a Zig-built install takes no toolchain. checks builds the Debug and slow units and runs the Python tests
# that call `zig fmt` and `zig cc`; None is an unsharded run.
ZIG_SHARDS = {None, 'checks', 'fixtures', 'zig-reference'}


def shard_needs_zig(shard):
    return (shard or None) in ZIG_SHARDS


def shard_needs_go(shard):
    return shard == 'suites' or shard_needs_zig(shard)


# The lanes whose development run uses nothing Zig built: neither the reference compiler nor its case runner.
NATIVE_ONLY = {'cases', 'cases-diagnostics', 'checking-heap', 'sanitized-runtime', 'written-static', 'case-containment',
               'case-classes', 'kova-check', 'difftest', 'c-table-parity', 'check-docs', 'ownership-fuzz', 'value-fuzz',
               'tls-suites', 'native-probes', 'bench'}


def native_lane(config, lane):
    if config.get('development_groups'):
        return lane != 'core' and development_group(config, lane)
    return config.get('compiler') == 'development' and lane in NATIVE_ONLY


def native_only(config):
    """Whether the run needs no Zig: one lane that uses none, or an arm64 Linux job's whole share of main."""
    groups = config.get('development_groups', ())
    if 'macos-arm64' in groups:  # the Mac's unit tests are Zig's
        return False
    if 'linux-arm64' in groups:
        return not config.get('full')
    return bool(config.get('only')) and not config.get('shard') and native_lane(config, config['only'])


def needs_zig(config):
    return shard_needs_zig(config.get('shard')) and not native_only(config)


def required_tools(config, env):
    if config.get('only') in ALONE:
        return found_tools([sys.executable, TIME, TIMEOUT, 'git', 'nice'], env)
    names = [sys.executable, TIME, *BASE_TOOLS]
    if needs_zig(config):
        names.append('zig')
    if config.get('only') not in BUILD_CHECKS:
        names += PROBE_TOOLS
    if config['tls_suites']:
        names += TLS_TOOLS
    if config.get('only') not in BUILD_CHECKS or config['tls_suites']:
        names += SCRIPT_TOOLS
    return found_tools(names, env)


def found_tools(names, env):
    found, missing = {}, []
    for group in names:
        matches = {name: Path(p).absolute() for name in group.split('|')
                   if (p := shutil.which(name, path=env.get('PATH')))}
        if not matches:
            missing.append(group)
        found.update(matches)
    if missing:
        raise ValueError('missing required host tools: ' + ', '.join(sorted(missing)))
    return found


def check_tool_capabilities(config, tools, env, scratch):
    if config.get('only') in BUILD_CHECKS | ALONE:
        return

    def probe(label, argv, *, source=None, environ=env):
        try:
            return subprocess.run(argv, input=source, text=True, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, cwd=scratch, env=environ, timeout=15, check=True).stdout
        except subprocess.CalledProcessError as exc:
            raise ValueError(f'preflight: {label} unavailable:\n{exc.stdout.strip()}') from None
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise ValueError(f'preflight: {label} unavailable: {exc}') from None

    output = scratch / 'tool-probe'
    try:
        clang = [tools['clang'], '-x', 'c', '-', '-o', output]
        main = 'int main(void) { return 0; }\n'
        probe('Clang ASan/UBSan', [*clang, '-fsanitize=address,undefined'], source=main)
        probe('Clang TSan', [*clang, '-fsanitize=thread'], source=main)
    finally:
        output.unlink(missing_ok=True)

    if config['tls_suites']:
        version = probe('Go for TLS suites', [tools['go'], 'env', 'GOVERSION'],
                        environ=dict(env, GOTOOLCHAIN='local')).strip()
        match = re.match(r'go(\d+)\.(\d+)', version)
        if not match or tuple(map(int, match.groups())) < (1, 26):
            raise ValueError(f'preflight: TLS suites need local Go 1.26+ (found {version!r})')
