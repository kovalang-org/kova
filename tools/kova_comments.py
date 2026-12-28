"""Fills the comments of generated Kova as the formatter does, for generators that have no `kova` to run."""

import re
import textwrap


def fill(source):
    """Fill each run of `// ` lines at the left margin to 100 columns. Plain paragraphs and
    `Also:` lines only: no lists or code."""
    def paragraph(match):
        text = ' '.join(line[3:] for line in match.group().splitlines())
        # A code span stays on one line.
        text = re.sub(r'`[^`]*`', lambda span: span.group().replace(' ', '\0'), text)
        lines = textwrap.wrap(text, 100, initial_indent='// ', subsequent_indent='// ',
                              break_long_words=False, break_on_hyphens=False)
        return '\n'.join(lines).replace('\0', ' ') + '\n'
    return re.sub(r'(?m)^// \S.*\n(?:// (?!Also: )\S.*\n)*', paragraph, source)
