"""Zig, C++ and Blood renderers for the swarm's generated graph."""

from functools import cache
import json

ZIG_BUILD = """\
const std = @import("std");

pub fn build(b: *std.Build) void {
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    });
    b.installArtifact(b.addExecutable(.{ .name = "buildcompare", .root_module = root }));

    const tests = b.addTest(.{ .root_module = root });
    b.step("tests-build", "Build the tests").dependOn(&tests.step);
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}
"""
ZIG_HUB = """\

pub const Record = struct { key: u64, value: u64 };

pub const Operation = union(enum) {
    add: u64,
    scale: u64,
    mix: u64,

    pub fn apply(op: Operation, value: u64) u64 {
        return switch (op) {
            .add => |amount| value +% amount,
            .scale => |factor| value *% factor,
            .mix => |bits| value ^ bits ^ @mix@,
        };
    }
};

pub fn tune(@params@) u64 {
    return @tune_body@;
}
"""
ZIG_LINK = """
pub fn link(x: u64) u64 {
    return (x ^ @link@) *% @factor@;
}
"""
ZIG_STEP = """
fn step_@i@(seed: u64) !u64 {
    const allocator = std.heap.smp_allocator;
    var rows: std.ArrayList(@q@Record) = .empty;
    defer rows.deinit(allocator);
    var sums = std.AutoHashMap(u64, u64).init(allocator);
    defer sums.deinit();
    var state = @dep@link(seed ^ @salt@);
    for (0..16) |key| {
        state = (@q@Operation{ .add = @offset@ }).apply(state);
        state = (@q@Operation{ .scale = @factor@ }).apply(state);
        const bucket = state & 7;
        try rows.append(allocator, .{ .key = bucket, .value = state ^ key });
    }
    for (rows.items) |row| {
        const prior = sums.get(row.key) orelse 0;
        const next = (@q@Operation{ .add = row.value }).apply(prior);
        try sums.put(row.key, next);
    }
    var score = seed;
    for (0..8) |key| {
        const value = sums.get(key) orelse 0;
        const mixed = (@q@Operation{ .mix = key }).apply(value);
        score = (@q@Operation{ .add = mixed }).apply(score);
    }
    return score;
}
"""


def zig_imports(names):
    return ''.join(f'const mod_{n} = @import("{n}.zig");\n' for n in names)


def zig_main(graph):
    names = [u.name for u in graph.units]
    text = 'const std = @import("std");\n' + zig_imports(names)
    text += '\npub fn main(init: std.process.Init) !void {\n'
    if names:
        text += f'    const score = try chain({graph.initial});\n'
    else:
        text += f'    const score: u64 = {graph.initial};\n'
    text += ('    var buf: [64]u8 = undefined;\n'
             '    var writer = std.Io.File.Writer.initStreaming(.stdout(), init.io, &buf);\n'
             '    try writer.interface.print("{d}\\n", .{score});\n'
             '    try writer.interface.flush();\n}\n')
    if names:
        text += ('\nfn chain(seed: u64) !u64 {\n    var score = seed;\n'
                 + ''.join(f'    score = try mod_{n}.evaluate(score);\n' for n in names)
                 + '    return score;\n}\n'
                 + '\ncomptime {\n' + ''.join(f'    _ = mod_{n};\n' for n in names) + '}\n')
        if graph.tests > 1:
            text += '\ntest "every unit" {\n    try std.testing.expectEqual(try chain(7), try chain(7));\n}\n'
    else:
        text += '\ntest "it builds" {\n    try std.testing.expect(true);\n}\n'
    return {'src/main.zig': text}


def zig_tests(count):
    return ''.join(f'\ntest "evaluate repeats{f" {i}" if i else ""}" {{\n'
                   f'    try std.testing.expectEqual(try evaluate({7 + i}), try evaluate({7 + i}));\n}}\n'
                   for i in range(count))


CPP_HUB_TYPES = """\
struct Record {
    std::uint64_t key;
    std::uint64_t value;
};

struct Add { std::uint64_t amount; };
struct Scale { std::uint64_t factor; };
struct Mix { std::uint64_t bits; };
using Operation = std::variant<Add, Scale, Mix>;

std::uint64_t apply(Operation op, std::uint64_t value);
std::uint64_t tune(@params@);
"""
CPP_HUB = """
std::uint64_t apply(Operation op, std::uint64_t value) {
    if (auto add = std::get_if<Add>(&op)) {
        return value + add->amount;
    }
    if (auto scale = std::get_if<Scale>(&op)) {
        return value * scale->factor;
    }
    return value ^ std::get<Mix>(op).bits ^ @mix@;
}

std::uint64_t tune(@params@) {
    return @tune_body@;
}
"""
CPP_LINK = """
std::uint64_t link(std::uint64_t x) {
    return (x ^ @link@) * @factor@;
}
"""
CPP_STEP = """
static std::uint64_t step_@i@(std::uint64_t seed) {
    std::vector<@q@Record> rows;
    std::unordered_map<std::uint64_t, std::uint64_t> sums;
    auto state = @dep@link(seed ^ @salt@);
    for (std::uint64_t key = 0; key < 16; ++key) {
        state = @q@apply(@q@Add{@offset@}, state);
        state = @q@apply(@q@Scale{@factor@}, state);
        const auto bucket = state & 7;
        rows.push_back({bucket, state ^ key});
    }
    for (const auto& row : rows) {
        auto& sum = sums[row.key];
        sum = @q@apply(@q@Add{row.value}, sum);
    }
    auto score = seed;
    for (std::uint64_t key = 0; key < 8; ++key) {
        const auto it = sums.find(key);
        const auto value = it == sums.end() ? 0 : it->second;
        const auto mixed = @q@apply(@q@Mix{key}, value);
        score = @q@apply(@q@Add{mixed}, score);
    }
    return score;
}
"""


def cpp_includes(names):
    return ''.join(f'#include "{n}.hpp"\n' for n in names)


def cpp_header(unit, hub_types):
    return ('#pragma once\n\n#include <cstdint>\n' + ('#include <variant>\n' if hub_types else '')
            + f'\nnamespace {unit.name} {{\n' + (hub_types or '')
            + ('std::uint64_t link(std::uint64_t x);\n' if unit.linked else '')
            + 'std::uint64_t evaluate(std::uint64_t seed);\n}\n')


@cache
def cpp_presets():
    configs = [dict(name=name, generator='Ninja', binaryDir=f'${{sourceDir}}/build/{name}',
                    cacheVariables=dict(CMAKE_BUILD_TYPE=tier, CMAKE_CXX_COMPILER='c++'))
               for name, tier in (('debug', 'Debug'), ('release', 'Release'))]
    builds, workflows = [], []
    for name, config, target in (('dev', 'debug', 'buildcompare'), ('release', 'release', 'buildcompare'),
                                 ('tests-build', 'debug', 'checks'), ('test', 'debug', 'check')):
        builds.append(dict(name=name, configurePreset=config, targets=[target]))
        workflows.append(dict(name=name, steps=[dict(type='configure', name=config), dict(type='build', name=name)]))
    return json.dumps(dict(version=6, configurePresets=configs, buildPresets=builds, workflowPresets=workflows),
                      indent=2) + '\n'


def cpp_main(graph):
    names = [u.name for u in graph.units]
    calls = ''.join(f'    score = {n}::evaluate(score);\n' for n in names)
    main = (cpp_includes(names) + '#include <cstdint>\n#include <iostream>\n\nint main() {\n'
            + f'    std::uint64_t score = {graph.initial};\n' + calls + '    std::cout << score << \'\\n\';\n}\n')
    checks = [(f'{n}_repeats_{i}', f'{n}::evaluate({7 + i}) == {n}::evaluate({7 + i})')
              for n in names for i in range(graph.tests)]
    test = cpp_includes(names) + '#include <string>\n'
    if names and graph.tests > 1:
        test += '\nstatic std::uint64_t chain(std::uint64_t score) {\n' + calls + '    return score;\n}\n'
        checks.append(('every_unit', 'chain(7) == chain(7)'))
    if not names:
        checks.append(('it_builds', 'true'))
    # A single test executable, with each check registered separately so CTest owns test selection and reporting.
    test += '\nint main(int argc, char** argv) {\n    bool (*const checks[])() = {\n'
    test += ''.join(f'        [] {{ return {expr}; }},\n' for _, expr in checks)
    test += ('    };\n    if (argc != 2) return 1;\n    const auto i = std::stoul(argv[1]);\n'
             '    return !(i < sizeof(checks) / sizeof(*checks) && checks[i]());\n}\n')
    cmake = ('cmake_minimum_required(VERSION 3.25)\nproject(buildcompare LANGUAGES CXX)\n'
             'set(CMAKE_CXX_STANDARD 17)\nset(CMAKE_CXX_STANDARD_REQUIRED ON)\n\n'
             'add_executable(buildcompare src/main.cpp)\nadd_executable(checks src/tests.cpp)\n')
    if names:
        cmake += ('add_library(units STATIC\n' + ''.join(f'    src/{n}.cpp\n' for n in names) + ')\n'
                  'target_link_libraries(buildcompare PRIVATE units)\ntarget_link_libraries(checks PRIVATE units)\n')
    cmake += ('\nenable_testing()\n' + ''.join(f'add_test(NAME {name} COMMAND checks {i})\n'
                                               for i, (name, _) in enumerate(checks))
              + '\nadd_custom_target(check\n    COMMAND ${CMAKE_CTEST_COMMAND} --output-on-failure\n'
                '    DEPENDS checks\n    USES_TERMINAL\n    VERBATIM\n)\n')
    return {'src/main.cpp': main, 'src/tests.cpp': test, 'CMakeLists.txt': cmake,
            'CMakePresets.json': cpp_presets()}


BLOOD_HUB = """\
namespace buildcompare.hub

@derive(Copy)
pub struct Record {
    pub key: u64
    pub value: u64
}

@derive(Copy)
pub enum Operation {
    Add { amount: u64 }
    Scale { factor: u64 }
    Mix { bits: u64 }
}

pub fn Operation.apply(op: Operation, value: u64) -> u64 {
    match op {
        .Add(amount) => value.wrapping_add(amount)
        .Scale(factor) => value.wrapping_mul(factor)
        .Mix(bits) => value ^ bits ^ @mix@
    }
}

pub fn tune(@params@) -> u64 {
    @tune_body@
}
"""
BLOOD_LINK = """
pub fn link(x: u64) -> u64 {
    (x ^ @link@).wrapping_mul(@factor@)
}
"""
BLOOD_STEP = """
priv fn step_@i@(seed: u64) -> u64 {
    let rows: Vec<@q@Record> = []
    let sums: Map<u64, u64> = Map.new()
    let state = @dep@link(seed ^ @salt@)
    for key in 0..16 {
        state = @q@Operation.Add(@offset@).apply(state)
        state = @q@Operation.Scale(@factor@).apply(state)
        let bucket = state & 7
        rows.push(@q@Record { key: bucket, value: state ^ key })
    }
    for row in rows {
        let prior = sums.lookup(row.key) ?? 0
        let next = @q@Operation.Add(row.value).apply(prior)
        sums.insert(row.key, next)
    }
    let score = seed
    for key in 0..8 {
        let value = sums.lookup(key) ?? 0
        let mixed = @q@Operation.Mix(key).apply(value)
        score = @q@Operation.Add(mixed).apply(score)
    }
    score
}
"""
BLOOD_PACKAGE = """\
Package {
    name: "buildcompare"
    version: "0.1.0"
    entry: "buildcompare.main"
}
"""


def blood_main(graph):
    names = [u.name for u in graph.units]
    calls = ''.join(f'    score = buildcompare.{n}.evaluate(score)\n' for n in names)
    files = {'package.blood': BLOOD_PACKAGE,
             'main.blood': 'namespace buildcompare\n\npub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {\n'
                           f'    let score: u64 = {graph.initial}\n' + calls
                           + '    std.sys.Stdio.write_out("$score\\n")?\n}\n'}
    if not names:
        files['main_tests.blood'] = 'namespace buildcompare\n\ntest "it builds" {\n    assert true\n}\n'
    elif graph.tests > 1:
        files['main_tests.blood'] = ('namespace buildcompare\n\npriv fn chain(seed: u64) -> u64 {\n    let score = seed\n' + calls
                                     + '    score\n}\n\ntest "every unit" {\n    assert chain(7) == chain(7)\n}\n')
    return files


def blood_tests(unit, count):
    return f'namespace buildcompare.{unit}\n' + ''.join(
        f'\ntest "evaluate repeats{f" {i}" if i else ""}" {{\n    assert evaluate({7 + i}) == evaluate({7 + i})\n}}\n'
        for i in range(count))
