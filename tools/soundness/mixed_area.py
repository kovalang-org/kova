"""What mixed.py knows of an area, and what the areas share."""
import collections

# lines: the function and its test. tags: the shapes of mixed.KNOWN that it has.
Function = collections.namedtuple('Function', 'number lines tags', defaults=((),))


class Area:
    """Functions by number. A number gives the same function for the same seed, whatever else a run asks for."""
    name = None
    size = 60  # functions in a package
    most = None  # functions there are, if not any number
    statements = 0  # the highest number of one that `made` can leave out
    modes = ()  # beside mixed.MODES
    files = {}  # of the package, beside its test file

    def numbers(self, seed, start, size):
        return range(start, start + size)

    def prelude(self, functions):
        """What stands above these functions."""
        raise NotImplementedError

    def made(self, seed, number, drop=()):
        """Function `number` without the statements `drop`; None where there is none."""
        raise NotImplementedError


def indent(lines, depth=1):
    out = []
    for line in lines:
        if line.startswith('}'):
            depth -= 1
        out.append('    ' * depth + line)
        if line.endswith('{'):
            depth += 1
    return out
