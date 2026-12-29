import json
import logging
import sys
import time


class JsonFormatter(logging.Formatter):
    converter = time.gmtime
    default_time_format = '%Y-%m-%dT%H:%M:%S'
    default_msec_format = '%s.%03dZ'

    encoder = json.JSONEncoder(separators=(',', ':'))

    def format(self, record):
        return self.encoder.encode(dict(time=self.formatTime(record), level=record.levelname,
                                        message=record.getMessage(), path=record.path, id=record.id, ms=record.ms))


def main(row, n):
    logging._srcfile = None
    logging.logThreads = logging.logProcesses = logging.logMultiprocessing = logging.logAsyncioTasks = False
    handler = logging.StreamHandler()
    handler.setFormatter(JsonFormatter())
    logger = logging.getLogger('bench')
    logger.setLevel(logging.INFO)
    logger.addHandler(handler)
    emit = logger.debug if row == 'skip' else logger.info

    def run(count):
        for i in range(count):
            emit('served', extra={'path': '/items', 'id': i, 'ms': i + .25})

    def mark():
        print('.', end='', flush=True)
        sys.stdin.read(1)

    if len(sys.argv) > 4:
        run(int(sys.argv[4]))
        mark()
    run(n)
    if len(sys.argv) > 4:
        mark()


if __name__ == '__main__':
    main(sys.argv[2], int(sys.argv[3]))
