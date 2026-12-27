"""The release workflow's last step: makes the GitHub Release of VERSION, tag v<VERSION> on the commit, with FILEs.

    python3 tools/release/publish.py VERSION FILE...

Write the release text in tools/release/notes/v<VERSION>.md. Run from a clean checkout of GITHUB_SHA with
`gh` signed in (GH_TOKEN) and the workflow’s GITHUB_REPOSITORY. VERSION must match kova.toml. PUBLISH=true
publishes; anything else makes a draft, which makes no tag. First it deletes every draft of tag v<VERSION>: a draft
makes no tag, so nothing else stops each run by hand adding another beside the release, and one of them published
from the web page would publish that run's commit. So a draft replaces the earlier ones, and publishing leaves none.

A version with a pre-release part (`0.2.0-rc.1`) is published as a pre-release. The release is the repository's
latest (the one `releases/latest/download/…` serves) when VERSION is a final version at least as high as every final
version tagged `v<version>` on origin, compared as versions (0.10.0 is above 0.9.0), so a run of an older version
that publishes after a newer one (a rerun, or one that finished late) leaves the newer one latest. A pre-release is
never latest, and its tags don't count against a final version; build metadata (`+…`) is ignored; tags that aren't
versions are too. An error of git or gh exits non-zero, and one before the release is made makes none.
"""

import os
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from release.version import checkout  # noqa: E402

SEMVER = re.compile(r'([0-9]+)\.([0-9]+)\.([0-9]+)(-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?')


def parse(version):
    m = SEMVER.fullmatch(version)
    if not m:
        raise ValueError(f'{version!r} is not a version')
    return m


def final(version):
    """A final version's (major, minor, patch); None for a pre-release or anything that isn't a version."""
    m = SEMVER.fullmatch(version)
    return tuple(map(int, m.group(1, 2, 3))) if m and not m[4] else None


def is_prerelease(version):
    return parse(version)[4] is not None


def is_latest(version, tags):
    parse(version)
    mine = final(version)
    released = [v for tag in tags if tag.startswith('v') and (v := final(tag[1:]))]
    return mine is not None and all(mine >= v for v in released)


def notes_file(version):
    return f'tools/release/notes/v{version}.md'


def create_args(version, files, repo, sha, publish, tags):
    """`gh release create`'s arguments. gh uploads to a draft and publishes it, which makes the tag, only once every
    file is up; a failed upload deletes the draft."""
    flags = [f'--latest={str(is_latest(version, tags)).lower()}'] if publish else ['--draft']
    if is_prerelease(version):
        flags.append('--prerelease')
    return ['release', 'create', f'v{version}', *files, '--repo', repo, '--target', sha, *flags,
            '--title', f'Kova {version}', '--notes-file', notes_file(version)]


def drafts(listing, tag):
    """The ids of the drafts of `tag`, from `id<TAB>tag` lines of the repository's drafts."""
    return [i for i, t in (line.split('\t') for line in listing.splitlines() if line) if t == tag]


def gh(*args):
    return subprocess.run(['gh', *args], check=True, stdout=subprocess.PIPE, text=True).stdout


def remote_tags():
    out = subprocess.run(['git', 'ls-remote', '--tags', '--refs', 'origin', 'refs/tags/v*'],
                         check=True, stdout=subprocess.PIPE, text=True).stdout
    return [line.split('\t')[1].removeprefix('refs/tags/') for line in out.splitlines()]


def main():
    if len(sys.argv) < 3:
        sys.exit('usage: python3 tools/release/publish.py VERSION FILE...')
    version, files = sys.argv[1], sys.argv[2:]
    repo, sha, publish = os.environ['GITHUB_REPOSITORY'], os.environ['GITHUB_SHA'], os.environ.get('PUBLISH') == 'true'
    expected, _ = checkout(Path.cwd())
    if version != expected:
        sys.exit(f'publish: tag v{version} does not match kova.toml (v{expected})')
    args = create_args(version, files, repo, sha, publish, remote_tags() if publish else [])
    notes = Path(notes_file(version))
    if not notes.is_file() or not notes.read_text(encoding='utf-8').strip():
        sys.exit(f'missing or empty release notes: {notes}')
    # A draft on GitHub has no tag yet, only the name it will make: it is found by listing.
    listing = gh('api', '--paginate', f'repos/{repo}/releases?per_page=100',
                 '--jq', '.[] | select(.draft) | "\\(.id)\\t\\(.tag_name)"')
    for i in drafts(listing, f'v{version}'):
        print(f'publish: deleting the earlier draft {i} of v{version}', flush=True)
        gh('api', '--method', 'DELETE', f'repos/{repo}/releases/{i}')
    print(gh(*args), end='')


if __name__ == '__main__':
    main()
