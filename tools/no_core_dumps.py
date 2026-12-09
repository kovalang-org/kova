"""Keep the programs a check runs, many of which crash on purpose, away from the core handler."""

import resource


def no_core_dumps():
    """Sets this process's core limit, and so its children's, to 1 byte.

    A limit of 0 still runs a piped core handler such as systemd-coredump, which the dying
    process waits for: seconds each on a busy host, and a stored core. Linux skips the pipe at
    exactly 1 byte, and a file core needs a page. The hard limit goes to 1 as well, so no child
    raises it again; one that lowers it to 0 brings the pipe back, so none should. A hard limit
    already at 0 can't be raised and is kept.
    """
    try:
        resource.setrlimit(resource.RLIMIT_CORE, (1, 1))
    except ValueError:
        pass
