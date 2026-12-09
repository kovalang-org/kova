"""Tests for the check that only src/host/ asks which machine the compiler runs on."""

import unittest

import host_lint


def lines(text):
    return [number for number, _ in host_lint.findings('src/x.zig', text)]


class HostLint(unittest.TestCase):
    def test_host_apis_and_builtin_targets_are_found(self):
        text = '\n'.join([
            'const linux = std.os.linux;',
            'const fd = std.posix.STDERR_FILENO;',
            'const p = std.c.getpid();',
            'extern "c" fn f() void;',
            'const t = @import("builtin").cpu.arch;',
            'const mode = @import("builtin").mode;',
            'const Thread = std.Thread;',
            'const native = std.zig.system.resolveTargetQuery(io, .{});',
            'const tag = @import("std").os.tag;',
            'const fd = @import("std").posix.STDIN_FILENO;',
            'const sep = std.fs.path.sep;',
            'const c = std.c;',
            'const h = std.crypto.hash;',
        ])
        self.assertEqual(lines(text), [1, 2, 3, 4, 5, 8, 9, 10, 12])

    def test_an_alias_of_builtin_is_followed(self):
        text = 'const host = @import("builtin");\nconst a = host.os.tag;\nconst b = host.is_test;\n'
        self.assertEqual(lines(text), [2])

    def test_comments_and_strings_are_not_code(self):
        text = '// std.posix is the host\'s\nconst s = "std.os.linux";\n'
        self.assertEqual(lines(text), [])

    def test_a_test_may_ask_where_it_says_why(self):
        text = '\n'.join([
            'test "a" {',
            '    // host: a file size limit only the host has',
            '    const l = std.posix.getrlimit(.FSIZE);',
            '    const m = std.posix.getrlimit(.STACK);',
            '}',
            'const n = std.posix.getrlimit(.CORE); // host: not in a test',
        ])
        self.assertEqual(lines(text), [4, 6])


if __name__ == '__main__':
    unittest.main()
