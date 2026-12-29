"""Fresh release builds. Only the last command in build() is measured."""
import errno
import json
import os
import re
from pathlib import Path
import shlex
import shutil
import subprocess as sp
import sys
import tempfile
import time

from common import ROOT

sys.path.append(str(ROOT / 'tools'))
import pinned  # noqa: E402

HERE = Path(__file__).resolve().parent
CACHE = ROOT / 'bench/out/build_vs_run'  # downloads, kept between runs, and each run's scratch directory
TOOLS = json.loads((HERE / 'tools.json').read_text())
SOURCES = json.loads((HERE / 'sources.json').read_text())
KOVA = APPS = None  # run.py's --kova and --apps
SUITES = {
    'kmark': 'cmark md4c pulldown-cmark pulldown-cmark+simd comrak markdown-rs goldmark md4x bmd kmark'.split(),
    'kjq': 'jq jaq gojq bjq kjq'.split(),
    'kvt': 'foot libvterm alacritty_terminal cvt libghostty-vt blood-vt kvt kvt+wasm'.split(),
}
KOVA_LANES = {*SUITES, 'kvt+wasm'}  # measured with --kova; the rest are peers
# compiler, command, executable, optional arguments
CARGO = 'cargo build --locked --offline --release'
LANES = {
    'cmark': ('cc', 'cmake --build build', 'build/src/cmark', '--unsafe'),
    'md4c': ('cc', 'cmake --build build', 'build/md2html/md2html'),
    'pulldown-cmark': ('rust', CARGO, 'target/release/pulldown-cmark'),
    'pulldown-cmark+simd': ('rust', CARGO + ' --features simd', 'target/release/pulldown-cmark'),
    'comrak': ('rust', CARGO, 'target/release/comrak-stdin'),
    'markdown-rs': ('rust', CARGO, 'target/release/markdown-rs-stdin'),
    'goldmark': ('go', 'go build', 'goldmark-stdin'),
    'md4x': ('zig', 'zig build -j4', 'zig-out/bin/md4x'),
    'bmd': ('blood', 'blood build --release bmd.main -o bmd', 'bmd', '--commonmark', '--unsafe-html'),
    'jq': ('cc', 'make', 'jq'),
    'jaq': ('rust', CARGO + ' -p jaq', 'target/release/jaq'),
    'gojq': ('go', 'go build "-ldflags=-s -w" -o gojq ./cmd/gojq', 'gojq'),
    'bjq': ('blood', 'blood build --release bjq.main -o bjq', 'bjq'),
    'foot': ('cc', 'make release', 'vt'),
    'libvterm': ('cc', 'make release', 'vt'),
    'alacritty_terminal': ('rust', CARGO, 'target/release/vt'),
    'cvt': ('go', 'go build', 'vt'),
    'libghostty-vt': ('zig-0.17', 'zig build -j4 -Doptimize=ReleaseFast', 'zig-out/bin/vt'),
    'blood-vt': ('blood', 'blood build --release vtdump.main -o vtdump', 'vtdump'),
    **{n: ('kova', f'kova build --release cmd/{n}', f'kova-out/release/{n}') for n in SUITES},
    'kvt+wasm': ('node', 'node build.mjs', 'vt'),
}
CONFIGURE = {
    'cmark': 'cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF',
    'md4c': 'cmake -S . -B build -DCMAKE_BUILD_TYPE=Release',
    'jq': './configure --with-oniguruma=builtin --disable-docs --disable-shared',
    'foot': 'make configure',
}
PACKAGES = {'bmd': ['apps/bmd', 'pkg/md', 'pkg/ansi', 'pkg/html'], 'bjq': ['apps/bjq', 'pkg/regex'],
            'blood-vt': ['pkg/vt', 'pkg/ui/tokens']}
WARM = {'go': 'go build std', 'blood': 'blood build --release',
        'zig': 'zig build -j4', 'zig-0.17': 'zig build -j4 -Doptimize=ReleaseFast'}


def run(args, **kw):
    sp.run(args, check=True, stdout=sp.DEVNULL, **kw)


def publish(tree, dest):
    # Only complete trees reach this name. Keep the first if two runs fetched the same pin.
    try:
        tree.rename(dest)
    except OSError as error:
        if error.errno not in (errno.EEXIST, errno.ENOTEMPTY):
            raise


def unpack(url, sha, dest, strip=1):
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        file = pinned.fetch(url, sha, Path(tmp) / 'archive')
        tree = Path(tmp) / 'tree'
        tree.mkdir()
        run(['tar', '-xf', file, '-C', tree, f'--strip-components={strip}'])
        publish(tree, dest)


def source(name):
    url, rev, *archive = SOURCES[name]
    dest = CACHE / 'src' / f'{name}-{rev}'
    dest.parent.mkdir(parents=True, exist_ok=True)
    if not dest.exists():
        if archive or len(rev) == 64:
            unpack(url, archive[0] if archive else rev, dest)
        else:
            if name in SUITES and APPS:
                url = APPS / name
            with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
                tree = Path(tmp) / 'repo'
                run(['git', 'init', '-q', tree])
                # A server's bad minute shouldn't cost the builds already done.
                for pause in 5, 60, None:
                    if not sp.run(['git', 'fetch', '-q', '--depth=1', url, rev], cwd=tree).returncode:
                        break
                    if pause is None:
                        raise SystemExit(f'cannot fetch {name} at {rev} from {url}')
                    time.sleep(pause)
                run(['git', 'checkout', '-q', '--detach', rev], cwd=tree)
                publish(tree, dest)
    return dest


def compiler(tool):
    if tool == 'cc':
        return Path('/usr/bin')
    if tool == 'kova':
        return KOVA.parent
    version, url, sha = TOOLS[tool]
    dest = CACHE / 'tools' / f'{tool}-{version}-{sha}'
    dest.parent.mkdir(parents=True, exist_ok=True)
    if not dest.exists():
        if tool == 'rust':
            with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
                src = Path(tmp) / 'rust'
                unpack(url, sha, src)
                run([src / 'install.sh', f'--prefix={tmp}/install', '--disable-ldconfig',
                     '--components=rustc,cargo,rust-std-x86_64-unknown-linux-gnu'])
                publish(Path(tmp) / 'install', dest)
        else:
            unpack(url, sha, dest, int(tool != 'blood'))
    return dest / 'bin' if tool in ('go', 'rust', 'node') else dest


def environment(tool, cache):
    # Nothing of the user's, and nothing an earlier build could have left in /tmp.
    tmp = cache / 'tmp'
    tmp.mkdir(exist_ok=True, parents=True)
    path = f'{compiler(tool)}:{KOVA.parent}' if tool == 'node' else compiler(tool)
    return dict(PATH=f'{path}:/usr/bin:/bin', LC_ALL='C', TZ='UTC', HOME=str(cache), TMPDIR=str(tmp),
                GOCACHE=str(cache / 'go'), GOMODCACHE=str(CACHE / 'modules'), GOFLAGS='-buildvcs=false',
                GOWORK='off', GOTOOLCHAIN='local', GOMAXPROCS='4', ZIG_GLOBAL_CACHE_DIR=str(cache / 'zig'),
                CARGO_HOME=str(CACHE / 'crates'), CARGO_BUILD_JOBS='4')


def foot_libs(prefix):
    prefix.mkdir()
    # Meson runs the compiler through ccache or sccache if it finds one, unless CC is set.
    env = dict(PATH='/usr/bin:/bin', HOME=str(prefix), LC_ALL='C', CC='cc',
               PKG_CONFIG_PATH=':'.join(str(prefix / d / 'pkgconfig') for d in ('lib64', 'lib', 'share')))
    shutil.copytree(source('utf8proc'), prefix / 'utf8proc')
    run(['make', 'install', f'prefix={prefix}', 'CFLAGS=-O2 -fPIC'], cwd=prefix / 'utf8proc', env=env)
    for name in ('tllist', 'wayland', 'fcft'):
        out = prefix / name
        run(['python3', source('meson') / 'meson.py', 'setup', '--buildtype=release', f'--prefix={prefix}',
             *(['-Dtests=false'] if name == 'wayland' else []), out, source(name)], env=env)
        run(['ninja', '-j4', '-C', out, 'install'], env=env)


def prepare(work, name):
    print('prepare', name, flush=True)
    tool = LANES[name][0]
    std = work / ('std-' + tool)
    if not std.exists():
        env = environment(tool, std)
        if tool in WARM:
            ready = work / ('warm-' + tool)
            if tool == 'go':
                ready.mkdir()
            else:
                shutil.copytree(HERE / 'warm' / tool, ready)
            run(shlex.split(WARM[tool]), cwd=ready, env=env)
    project = work / name
    driver = HERE / 'drivers' / name
    if driver.exists():
        shutil.copytree(driver, project)
    if name in PACKAGES:
        for package in PACKAGES[name]:
            shutil.copytree(source('blood') / package, project / package)
        if not driver.exists():
            (project / 'workspace.blood').write_text(f'Workspace {{ members: {json.dumps(PACKAGES[name])} }}\n')
    else:
        shutil.copytree(source(name.split('+')[0]), project / 'upstream' if driver.exists() else project,
                        ignore=shutil.ignore_patterns('.git'))
    if name in SUITES:
        # The pinned apps use the pre-0.3 spellings of C exports and callback types.
        for path in (project / 'src').rglob('*.kova'):
            text = path.read_text()
            updated = re.sub(r'^export (fn|const|struct) ', r'export c \1 ', text, flags=re.M)
            updated = updated.replace(': export fn(', ': c fn(')
            if updated != text:
                path.write_text(updated)
        # Let this compiler wrap comments. Keep only its source edits, not its build cache.
        with tempfile.TemporaryDirectory(dir=work) as tmp:
            run(['kova', 'check'], cwd=project, env=environment(tool, Path(tmp)))
        if (project / 'kova-out').exists():
            shutil.rmtree(project / 'kova-out')
    if name == 'foot':
        foot_libs(work / 'prefix')
        (project / 'prefix').symlink_to(work / 'prefix')
    if tool == 'rust':
        with tempfile.TemporaryDirectory(dir=work) as tmp:
            run(['cargo', 'fetch', '--locked'], cwd=project, env=environment(tool, Path(tmp)))
    if tool == 'node':
        with tempfile.TemporaryDirectory(dir=work) as tmp:
            run(['npm', 'ci', '--no-audit', '--no-fund'], cwd=project / 'upstream/js', env=environment(tool, Path(tmp)))


def build(work, name, measure=None):
    tool, command, exe, *args = LANES[name]
    root = work / 'timed' if measure else work / ('build-' + name)
    if root.exists():
        shutil.rmtree(root)
    cwd = root / 'project'
    shutil.copytree(work / name, cwd, symlinks=True)
    shutil.copytree(work / ('std-' + tool), root / 'cache', symlinks=True)
    env = environment(tool, root / 'cache')
    if measure:
        env['GOPROXY'] = 'off'
        # Zig may discover lazy dependencies only during an actual build. Reuse
        # just the packages the checked build fetched, not its object cache.
        packages = work / ('build-' + name) / 'project/zig-pkg'
        if tool.startswith('zig') and packages.exists():
            shutil.copytree(packages, cwd / 'zig-pkg', dirs_exist_ok=True)
    if name in CONFIGURE:
        run(shlex.split(CONFIGURE[name]), cwd=cwd, env=env)
    if measure:
        os.sync()  # or this build shares the disk with the copies just made
        reading = measure(shlex.split(command), cwd, env, cwd / exe)
    else:
        reading = run(shlex.split(command), cwd=cwd, env=env)
    return [str(cwd / exe), *args], reading
