"""The compiler's package, which shares the repository root with everything else: which files are its own."""
import shutil

PARTS = ('kova.toml', 'c.h', 'cmd', 'src')


def copy(root, dest):
    """Copy the package alone. A development build rewrites unformatted sources, so a check builds a copy."""
    dest.mkdir(parents=True, exist_ok=True)
    for name in PARTS:
        path = root / name
        if path.is_dir():
            shutil.copytree(path, dest / name, symlinks=True)
        elif path.exists():
            shutil.copy2(path, dest)
