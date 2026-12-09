"""Check the batch gate's host prerequisites before dispatch."""

from pathlib import Path
import re
import shutil
import subprocess
import sys


BASE_TOOLS = '''ar as bash cat cc clang cp dd echo env false flock gcc git git-upload-pack head id
               ld ls mkdir mv nice nm printf pwd python3 readelf rm sh /bin/sh sleep sort
               systemctl systemd-run taskset timeout true yes zig'''.split()
SCRIPT_TOOLS = 'awk cut diff dirname grep mktemp realpath sed tail wc'.split()
PROBE_TOOLS = 'chmod cmp ln stat strace touch /bin/false'.split()
TLS_TOOLS = 'comm curl go gzip mkfifo od openssl paste seq sha256sum tar tr'.split()


BUILD_CHECKS = {'python-tests', 'check-docs', 'debug-units', 'release-units', 'test-slow', 'release-build', 'zig-fmt'}


def required_tools(config, heavy, env):
    names = [heavy, sys.executable, '/usr/bin/time', *BASE_TOOLS]
    if config.get('only') not in BUILD_CHECKS:
        names += PROBE_TOOLS
    if config['tls_suites']:
        names += TLS_TOOLS
    if config.get('only') not in BUILD_CHECKS or config['tls_suites']:
        names += SCRIPT_TOOLS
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
    if config.get('only') in BUILD_CHECKS:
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
