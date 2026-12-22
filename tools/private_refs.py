#!/usr/bin/env python3
"""Check tracked contents, or commit messages, for references that public readers cannot follow."""

import argparse
from collections import Counter
import gzip
import os
from pathlib import Path
import posixpath
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
EXEMPT_FILES = {'tools/difftest-expected.jsonl'}  # Frozen results, not prose.
VENDORED_TREES = ('vendor/', 'lib/std/math/musl/', 'lib/std/password_kdf/monocypher/')
# A third-party task board under bench/ap[e]/: the original (go/) and its ports, one per language. The board's own
# vocabulary shares the forms of task and decision IDs and the name of a private directory: in a port's files those
# rules don't apply, the rest do. The original, and the text a port embeds (framework/, or src/framework/ where it is
# a module of string constants), are the original's, byte for byte, and are skipped whole. READMEs are ours, checked
# in full.
PORTED_TREE = re.compile(r'bench/ap[e]/[^/]+/')
PORTED_TEXT = re.compile(r'bench/ap[e]/(?:go/(?!README\.md$)|[^/]+/(?:src/)?framework/)')
PORTED_VOCABULARY = frozenset({'task ID', 'decision ID', 'private directory', 'quoted private directory'})
# A benchmark receipt (JSON, read decompressed) names that board's program by its directory's name, quoted as a
# value or a key (the swarm's `size`): a program, not a directory. Only that quoted name is dropped before the scan;
# a path to it, and the other names, are still checked.
RECEIPT = re.compile(r'bench/results/[^/]+\.json\.gz')
PORTED_NAME = re.compile(r'"ap[e]"')
# Under vendor/, what Kova writes is public too: each package's notes and carried patches in whole, and in
# the third-party files the edits marked with Kova's name.
VENDOR_NOTES = re.compile(r'vendor/[^/]+/(?:README[^/]*\.md|patches/.*)')
VENDOR_EDIT = re.compile(r'(?i:kova)')
# Only the first complete, non-nested pointer block in the root instructions.
LOCAL_POINTER = re.compile(r'^<!-- ap[e] -->\n(?:(?!<!-- /?ap[e] -->$)[^\n]*\n)*<!-- /ap[e] -->$', re.M)
MACRO_NAME = re.compile(r'[A-Z][A-Z0-9_]*')

# A directory reference starts at a path component, not inside an identifier.
COMPONENT = r'(?<![\w-])'
PRIVATE = {
    # Task numbering starts at one; sanitizer reports use zero-based thread names.
    'task ID': r'\bT[1-9][0-9]{0,4}(?:-[a-z][\w-]*)?\b',
    'decision ID': r'(?<!\\u\{)\bD[0-9]{1,3}\b',
    'step ID': r'\b(?!(?<=Amazon )S[3]\b)S[0-9]{1,3}[a-z]?\b',
    'batch ID': r'\bB[0-9]{2}\b',
    'checker note': r'\b(?:DECIDE[D]|[Ss]top[s]?)\s+[0-9]{1,4}\b',
    # bench/ap[e]/ holds the ported task board (PORTED_TREE), a public directory.
    'private directory': COMPONENT + r'(?:(?<!bench/)ap[e]|re[f]|dryru[n]|spike[s]|agent-lang-w[t])/',
    # A bare `ref` is also a Git ref or a reference in the compiler, not necessarily a path.
    'quoted private directory': r'''(?P<dir_quote>["'`])(?:ap[e]|dryru[n]|spike[s]|agent-lang-w[t])(?P=dir_quote)''',
    # Homebrew's fixed prefix on Linux is the same on every machine, not one of ours.
    'absolute path': r'(?<![\w./])/(?:hom[e]/(?!linuxbrew/)|var/tm[p]/)',
    # The build and test pipeline itself uses phases numbered zero and one.
    'numbered plan': (r'(?i:\b(?:stage\s+(?:[2-9]|[1-9][0-9]+)|'
                      r'(?:batch|gate)\s+[0-9]+)[a-z]?\b)(?!\s+of\b)'),
    'project process': (r'(?i:\b(?:subagen[t]s?|orchestrato[r]s?|review roun[d]s?|fresh reviewe[r]s?|'
                        r'reviewer (?:approved|asked|said)|pending the owne[r]|on owner g[o]|'
                        r'the owner (?:approved|decided|asked)|owner[’\']s (?:go|decision|call)|'
                        r'owner,? 20[0-9]{2}-[0-9]{2}-[0-9]{2})(?!\w))'),
}
STD = {
    'design path': COMPONENT + r'desig[n]/',
    'brief': r'\bBRIE[F]\b',
    'cases path': COMPONENT + r'tests/case[s]/',
    'numbered question': r'(?i:\bquestions?\s+[0-9]+[a-z]?\b)',
    # A package can use its own vendor directory for C sources.
    'repository path': (COMPONENT + r'(?:compiler/(?:src|cmd|tests|pilots)/|src/(?:[\w.-]+/)*[\w.-]+\.(?:zig|md)|'
                        r'lib/(?:std|runtime)(?:/|\b)|tests/probes/|tools/|bench/|vendor/(?:aro|mimalloc)(?:/|\b)|'
                        r'docs/[\w.-]+\.md|(?:\.\./)+[\w.-]+\.kova)|\bbuild(?:_runtime)?\.zig\b'),
}


def patterns(rules):
    return re.compile('|'.join(f'(?P<p{i}>{expr})' for i, expr in enumerate(rules.values()))), tuple(rules)


PRIVATE_SCAN = patterns(PRIVATE)
STD_SCAN = patterns(STD)
STD_TREES = ('lib/std/', 'docs/', 'lib/runtime/')
# The compiler's sources, in Kova and, while it is kept, in Zig: the text in their literals reaches users.
COMPILER = re.compile(r'compiler/(?:src|cmd)/.*(?<!\.test)\.kova|src/.*\.zig')
# How a Kova compiler message names the Zig function a refusal stands for, as `zig:core/build.zig:fragments`.
PORTED_FROM = re.compile(r'\bzig:[\w./-]+')
# Match Zig and Kova literals (including multiline literal lines) but not comments.
ZIG_TEXT = re.compile(r'//[^\n]*|"(?:\\.|[^"\\\n])*"|\\\\[^\n]*')
EMBED = re.compile(r'@embedFile\s*\(\s*"([^"\n]+)"\s*\)')
# Long encoded tokens are data, not prose references even when punctuation
# separates out a short token that looks like an ID.
ENCODED = re.compile(r'[A-Za-z0-9+/=]{32,}')
# An ambiguous batch token can also be a type name in declarations and type expressions.
TYPE_USE = re.compile(r'(?:\bstruct\s+|[:<?!\]]|\)\s)\s*$')


def tracked(root):
    raw = subprocess.check_output(['git', 'ls-files', '-z', '--cached', '--deduplicate'], cwd=root)
    return [os.fsdecode(path) for path in raw.split(b'\0') if path]


def contents(root, name):
    path = root / name
    try:
        if path.is_symlink():
            return os.readlink(path)
        if RECEIPT.fullmatch(name):
            with gzip.open(path, 'rt', encoding='utf-8') as receipt:
                return receipt.read()
        raw = path.read_bytes()
        return '' if b'\0' in raw else raw.decode('utf-8', errors='surrogateescape')
    except FileNotFoundError:  # A tracked deletion in the worktree is no longer published.
        return ''


def matches(text, scanner, *, code=False):
    regex, names = scanner
    seen = set()
    encoded = None
    literals = None
    for m in regex.finditer(text):
        name = names[int(m.lastgroup[1:])]
        if name in seen:
            continue
        if name.endswith(' ID'):
            if encoded is None:
                encoded = list(ENCODED.finditer(text))
            if any(part.start() <= m.start() < part.end() for part in encoded):
                continue
            if code and name == 'batch ID' and (TYPE_USE.search(text[:m.start()]) or text[m.end():].startswith('{')):
                if literals is None:
                    literals = list(ZIG_TEXT.finditer(text))
                if not any(part.start() <= m.start() < part.end() for part in literals):
                    continue
        seen.add(name)
        yield name, m[0]


def embed_targets(text):
    """Ignore calls quoted in a literal or mentioned in a comment."""
    tokens = iter(ZIG_TEXT.finditer(text))
    token = next(tokens, None)
    for embed in EMBED.finditer(text):
        while token and token.end() <= embed.start():
            token = next(tokens, None)
        if not token or embed.start() < token.start():
            yield embed[1]


def scan(root, paths=None):
    """Every tracked file's findings; with `paths`, only those files' and what a Zig file among them embeds
    (a new embed makes its target public whole)."""
    names = [name for name in tracked(root)
             if name not in EXEMPT_FILES and (not name.startswith(VENDORED_TREES) or name.startswith('vendor/'))
             and not PORTED_TEXT.match(name)]
    # Literal embeds outside the standard library, runtime and guides are relative
    # to their Zig source file. Generated modules and third-party inputs are not tracked here.
    zig = {name: contents(root, name) for name in names
           if name.startswith('src/') and name.endswith('.zig')}
    embeds = {name: {posixpath.normpath(posixpath.join(posixpath.dirname(name), target))
                     for target in embed_targets(text)} for name, text in zig.items()}
    embedded = set().union(*embeds.values())
    if paths is not None:
        wanted = set(paths).union(*(embeds.get(path, ()) for path in paths))
        names = [name for name in names if name in wanted]
    for name in names:
        text = zig[name] if name in zig else contents(root, name)
        if name == 'AGENTS.md':
            text = LOCAL_POINTER.sub(lambda block: '\n' * block[0].count('\n'), text, count=1)
        elif RECEIPT.fullmatch(name):
            text = PORTED_NAME.sub('""', text)
        whole = name.startswith(STD_TREES) or name in embedded
        edits_only = name.startswith('vendor/') and not VENDOR_NOTES.fullmatch(name)
        ported = PORTED_TREE.match(name) and not posixpath.basename(name).startswith('README')
        for number, line in enumerate(text.split('\n'), 1):
            if edits_only and not VENDOR_EDIT.search(line):
                continue
            # The generated C macro inventory is one identifier per row. Its header is prose.
            if name == 'src/checker/c_macros.txt' and MACRO_NAME.fullmatch(line):
                continue
            for rule, token in matches(line, PRIVATE_SCAN, code=name.endswith(('.zig', '.kova'))):
                if not (ported and rule in PORTED_VOCABULARY):
                    yield name, number, rule, token
            if whole:
                literals = (line,)
            elif COMPILER.fullmatch(name):
                literals = (PORTED_FROM.sub('', m[0]) for m in ZIG_TEXT.finditer(line) if not m[0].startswith('//'))
            else:
                continue
            findings = set()
            for literal in literals:
                for rule, token in matches(literal, STD_SCAN):
                    if not whole and rule in ('repository path', 'cases path') and not re.search(r'\s', literal):
                        # Compiler file operands use repository paths too. Require prose.
                        continue
                    if (rule, token) not in findings:
                        yield name, number, rule, token
                        findings.add((rule, token))


def messages(root, revisions):
    """Each line of a commit message in `git log REVISIONS` with a private reference, as (commit, line number, rule,
    token, line). A message is prose in whole: none of the files' exemptions apply, the ported board's included."""
    raw = subprocess.check_output(['git', 'log', '-z', '--format=%H%n%B', *revisions, '--'], cwd=root)
    for record in raw.split(b'\0'):
        commit, _, body = record.decode('utf-8', errors='surrogateescape').partition('\n')
        for number, line in enumerate(body.split('\n'), 1):
            for rule, token in matches(line, PRIVATE_SCAN):
                yield commit, number, rule, token, line


def check_messages(root, revisions):
    hits = 0
    for commit, number, rule, token, line in messages(root, revisions):
        print(f'{commit[:12]} message line {number}: {rule}: {token!r}\n    {line}')
        hits += 1
    return not hits, f'private references in commit messages: {hits} hit(s)'


def check(root, *, strict, paths=None):
    counts = Counter()
    for path, line, rule, token in scan(root, paths):
        print(f'{path}:{line}: {rule}: {token!r}')
        counts[path.split('/', 1)[0] if '/' in path else '(root)'] += 1
    areas = ', '.join(f'{area}={count}' for area, count in sorted(counts.items()))
    summary = f'private references: {sum(counts.values())} hit(s)'
    if areas:
        summary += f' ({areas})' + ('' if strict else ' [report only]')
    return not (strict and counts), summary


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--strict', action='store_true', help='exit 1 on findings')
    parser.add_argument('--messages', action='store_true',
                        help='check the messages of the commits `git log ARGS` lists instead of files; always strict')
    parser.add_argument('paths', nargs='*', help='check only these files (and what a Zig file among them embeds)')
    args = parser.parse_args(argv)
    if args.messages:
        ok, summary = check_messages(ROOT, args.paths or ['HEAD'])
    else:
        ok, summary = check(ROOT, strict=args.strict, paths=args.paths or None)
    print(summary)
    return 0 if ok else 1


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, subprocess.CalledProcessError) as exc:
        sys.exit(f'private references: {exc}')
