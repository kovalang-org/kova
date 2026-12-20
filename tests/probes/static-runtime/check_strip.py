#!/usr/bin/env python3
"""Check debug removal and deterministic archive names in the installed musl bundle."""
import struct
import sys
from pathlib import Path


def cstr(data, offset):
    return data[offset:data.index(b"\0", offset)]


def objects(path):
    blob = path.read_bytes()
    if path.suffix == ".o":
        return (), [(path.name.encode(), blob)], ()
    assert blob[:8] == b"!<arch>\n"
    pos, entries, members, member_indices = 8, [], [], {}
    headers, longnames = [], None
    while pos < len(blob):
        header = blob[pos:pos + 60]
        assert header[58:] == b"`\n"
        name, size = header[:16].rstrip(), int(header[48:58])
        body = blob[pos + 60:pos + 60 + size]
        assert len(body) == size
        if size % 2:
            assert blob[pos + 60 + size:pos + 61 + size] == b"\n"
        headers.append(header[:48] + header[58:])
        if name == b"/":
            assert pos == 8
            count, = struct.unpack_from(">I", body)
            offsets = struct.unpack_from(f">{count}I", body, 4)
            names = body[4 + 4 * count:].split(b"\0")
            assert len(names) > count and all(names[:count]) and not any(names[count:])
            entries = list(zip(names[:count], offsets))
        elif name == b"//":
            assert longnames is None and not members
            longnames = body
        else:
            if name.startswith(b"/"):
                start = int(name[1:])
                assert longnames is not None and (start == 0 or longnames[start - 2:start] == b"/\n")
                name = longnames[start:longnames.index(b"/\n", start)]
                assert name and b"\n" not in name
            else:
                name = name.removesuffix(b"/")
            member_indices[pos] = len(members)
            members.append((name, body))
        pos += 60 + size + size % 2
    assert pos == len(blob) and entries and members
    return ([(name, member_indices[offset]) for name, offset in entries], members,
            (headers, longnames))


def sections(blob, rewritten=False):
    assert blob[:7] == b"\x7fELF\x02\x01\x01"
    offset, = struct.unpack_from("<Q", blob, 40)
    stride, count, names = struct.unpack_from("<HHH", blob, 58)
    assert stride == 64 and 0 < names < count
    if rewritten:
        assert offset >= 64 and offset % 8 == 0 and offset + count * stride == len(blob)
    table = [struct.unpack_from("<IIQQQQIIQQ", blob, offset + stride * i) for i in range(count)]

    def data(h):
        if rewritten and h[1] != 0:
            assert 64 <= h[4] <= offset and h[4] % max(h[8], 1) == 0
            assert h[1] == 8 or h[4] + h[5] <= offset
        body = blob[h[4]:h[4] + h[5]] if h[1] != 8 else b""  # SHT_NOBITS
        assert h[1] == 8 or len(body) == h[5]
        return body

    strings = data(table[names])
    return [(cstr(strings, h[0]), h[:4] + h[5:], data(h)) for h in table]


def check_object(before, after):
    assert before[:40] + before[48:64] == after[:40] + after[48:64]  # Only e_shoff can move.
    old, new = sections(before), sections(after, rewritten=before != after)
    assert len(old) == len(new)
    debug = {i for i, (name, _, _) in enumerate(old) if name.startswith((b".debug_", b".zdebug_"))}
    removed = debug | {i for i, (_, h, _) in enumerate(old) if h[1] in (4, 9) and h[6] in debug}
    alloc = relocs = symbols = groups = 0
    for i, ((name, h, data), (new_name, new_h, new_data)) in enumerate(zip(old, new)):
        if i in removed:
            assert not (new_name or any(new_h) or new_data), name
            continue
        assert (name, h) == (new_name, new_h), name
        if h[1] == 2:  # SHT_SYMTAB: only symbols of removed sections may change.
            assert len(data) == len(new_data) and len(data) % 24 == 0
            for pos in range(0, len(data), 24):
                symbol = data[pos:pos + 24]
                target, = struct.unpack_from("<H", symbol, 6)
                if target in removed:
                    assert symbol[4] == 3  # Local STT_SECTION, never a named definition.
                    expected = struct.pack("<IBBHQQ", 0, 0, 0, 0xfff1, 0, 0)
                else:
                    assert target < len(old) or target in (0xfff1, 0xfff2), target
                    expected = symbol
                    symbols += 1
                assert new_data[pos:pos + 24] == expected, (name, pos // 24)
        else:
            assert data == new_data, name  # Includes raw REL(A), not just decoded targets.
        if h[1] == 17:  # SHT_GROUP: unchanged words must still name live sections.
            flags, *members = struct.unpack(f"<{len(data) // 4}I", data)
            assert members and all(0 < j < len(new) and new[j][1][1] != 0 for j in members)
            groups += 1
        alloc += bool(h[2] & 2)
        relocs += h[1] in (4, 9)
    return alloc, relocs, symbols, groups, len(removed)


def archive_headers(names):
    # The collector removes cache directories and writes deterministic ar
    # headers. Reconstruct the exact short names, offsets and GNU name table.
    headers = [b"/               0           0     0     0       `\n"]
    table = bytearray()
    for name in names:
        if len(name) > 15:
            field = b"/%d" % len(table)
            table.extend(name + b"/\n")
        else:
            field = name + b"/"
        headers.append(field.ljust(16) + b"0           0     0     644     `\n")
    if table:
        headers.insert(1, b"//".ljust(48) + b"`\n")
        if len(table) % 2:
            table.extend(b"\n")
    return headers, table or None


def check(before, after):
    old_index, old_objs, _ = objects(before)
    new_index, new_objs, new_headers = objects(after)
    names = [n.rsplit(b"/", 1)[-1] for n, _ in old_objs]
    if before.suffix == ".a":
        assert archive_headers(names) == new_headers, before.name
    assert old_index == new_index, before.name
    assert names == [n for n, _ in new_objs], before.name
    alloc = relocs = symbols = groups = removed = 0
    for (member, old), (_, new) in zip(old_objs, new_objs):
        try:
            a, r, s, g, d = check_object(old, new)
        except (AssertionError, ValueError, struct.error) as err:
            raise AssertionError(f"{before.name}({member.decode()}): {err}") from err
        alloc, relocs, symbols, groups, removed = alloc + a, relocs + r, symbols + s, groups + g, removed + d
    assert alloc and relocs and removed, before.name
    print(f"{before.name}: {len(old_objs)} objects, {alloc} allocated sections and "
          f"{relocs} non-debug relocation sections, {symbols} symbol entries and "
          f"{groups} groups identical; {removed} debug sections removed")


if __name__ == "__main__":
    if not __debug__:
        sys.exit("archive checks require Python assertions; disable optimization")
    if len(sys.argv) != 3:
        sys.exit(f"usage: {sys.argv[0]} <unstripped inputs dir> <installed x86_64-linux-musl dir>")
    for name in ("crt1.o", "libc.a", "libzigc.a", "libcompiler_rt.a"):
        check(Path(sys.argv[1]) / name, Path(sys.argv[2]) / name)
