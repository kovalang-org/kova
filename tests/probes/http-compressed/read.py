"""Reads what the server at sys.argv[1] compresses as zlib does, which is not Kova's own decoder."""
import http.client
import subprocess
import sys
import zlib

server = subprocess.Popen([sys.argv[1]], stdout=subprocess.PIPE, text=True)
try:
    connection = http.client.HTTPConnection('127.0.0.1', int(server.stdout.readline()), timeout=20)

    connection.request('GET', '/words/5000', headers={'accept-encoding': 'gzip'})
    answer = connection.getresponse()
    body = answer.read()
    assert answer.headers['content-encoding'] == 'gzip' and answer.headers['vary'] == 'accept-encoding'
    assert len(body) == int(answer.headers['content-length']) < 1000
    assert zlib.decompress(body, 31) == b'a few words ' * 5000

    # The stream goes on for an hour, so only a flushed write can be read now.
    connection.request('GET', '/events', headers={'accept-encoding': 'gzip'})
    answer = connection.getresponse()
    assert answer.headers['content-encoding'] == 'gzip'
    decoder, text = zlib.decompressobj(31), b''
    while text != b'data: one\n\n':
        piece = answer.read1()
        assert piece, text
        text += decoder.decompress(piece)
    print('zlib reads a whole answer, and a write before the next')
finally:
    server.kill()
    server.wait()
