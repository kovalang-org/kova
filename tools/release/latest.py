"""Whether the release of VERSION is to be the repository's latest, the one `releases/latest/download/…` serves:
prints `true` or `false`, for `gh release create --latest=…` (left out, GitHub makes every new release latest).

    python3 tools/release/latest.py VERSION

Run from a clone. The answer is `true` when VERSION is a final version at least as high as every final version
tagged `v<version>` on origin, compared as versions (0.10.0 is above 0.9.0), so a run of an older version that
publishes after a newer one (a rerun, or one that finished late) leaves the newer one latest. A pre-release
(`0.2.0-rc.1`) is never latest, and its tags don't count against a final version; build metadata (`+…`) is ignored;
tags that aren't versions are too. One `git ls-remote` of origin's tags: an error there exits non-zero, so it never
reads as either answer.
"""

import re
import subprocess
import sys

SEMVER = re.compile(r'([0-9]+)\.([0-9]+)\.([0-9]+)(-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?')


def final(version):
    """A final version's (major, minor, patch); None for a pre-release or anything that isn't a version."""
    m = SEMVER.fullmatch(version)
    return tuple(map(int, m.group(1, 2, 3))) if m and not m[4] else None


def is_latest(version, tags):
    if not SEMVER.fullmatch(version):
        raise ValueError(f'{version!r} is not a version')
    mine = final(version)
    released = [v for tag in tags if tag.startswith('v') and (v := final(tag[1:]))]
    return mine is not None and all(mine >= v for v in released)


def remote_tags():
    out = subprocess.run(['git', 'ls-remote', '--tags', '--refs', 'origin', 'refs/tags/v*'],
                         check=True, stdout=subprocess.PIPE, text=True).stdout
    return [line.split('\t')[1].removeprefix('refs/tags/') for line in out.splitlines()]


def main():
    if len(sys.argv) != 2:
        sys.exit('usage: python3 tools/release/latest.py VERSION')
    print('true' if is_latest(sys.argv[1], remote_tags()) else 'false')


if __name__ == '__main__':
    main()
