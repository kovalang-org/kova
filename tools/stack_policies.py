"""The desktop build alone can't tell if a new stack launch is missing in the browser."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
READS = r'(?:src/\w+/native|tools/playground/\w+/bounded)_stack\.kova$'


def launches(path, prefix=''):
    # The formatted signature and first statement of each launch.
    return dict(re.findall(r'(?m)^' + re.escape(prefix) + r'((?:pub )?fn [^{}]+) \{\n    (.*)', path.read_text()))


def main():
    for module in ('parser', 'tables', 'checker'):
        native = Path('src', module, 'native_stack.kova')
        bounded = Path('tools/playground', module, 'bounded_stack.kova')
        desktop = launches(ROOT / native, '#c(blocks)\n')
        browser = launches(ROOT / bounded)
        for source, target, missing in ((native, bounded, desktop.keys() - browser.keys()),
                                        (bounded, native, browser.keys() - desktop.keys())):
            if missing:
                raise SystemExit(f'{target}: match this launch from {source}: {min(missing)}')
        for signature, first in browser.items():
            if first != 'host::require_stack()':
                raise SystemExit(f'{bounded}: call host::require_stack() first in {signature}')


if __name__ == '__main__':
    main()
