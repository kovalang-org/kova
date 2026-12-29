"""Exercise the syscall audit without depending on thread scheduling."""
import json
from pathlib import Path
import tempfile
import unittest

from log.run import trace_writes, verify


def record(i):
    return (json.dumps(dict(time='1970-01-01T00:00:00.000Z', level='info', message='served',
                            path='/items', id=i, ms=i + .25)) + '\n').encode()


class TraceTest(unittest.TestCase):
    def check_trace(self, records):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            with (tmp / 'trace').open('w') as f:
                for i, data in enumerate(records):
                    encoded = ''.join(f'\\x{byte:02x}' for byte in data)
                    call = f'{10+i%2} 1.{i} write(2<\\x61>, "{encoded}", {len(data)}'
                    if i == 0:
                        print(call, '<unfinished ...>', file=f)
                    else:
                        print(call + ') =', len(data), file=f)
                        if i == 1:
                            print('10 1.15 <... write resumed>) =', len(records[0]), file=f)
            lines, _, _ = trace_writes(tmp, b'a', 'zap', 'test')
            (tmp / 'sample').write_bytes(b''.join(lines))
            verify(tmp / 'sample', 'zap', 'json', 4, 0, 1)

    def test_interleaving(self):
        a, b, c, d = map(record, range(4))
        self.check_trace([a, b, c, d])
        for bad in ([a, b, d], [a, b, b, d], [a, c, b, d], [a+b, c, d], [a, b[:5], b[5:], c, d]):
            with self.assertRaises(ValueError):
                self.check_trace(bad)


if __name__ == '__main__':
    unittest.main()
