"""Installed HTTP client. Run with python3.11 ios_https.py KOVA (iOS archives, Xcode, OpenSSL 3.5)."""
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import plistlib
import shutil
import ssl
import subprocess
import sys
import tempfile
from threading import Thread
import time

from ios_object import SLICES, output
from runtime_conformance import simulator

HERE = Path(__file__).resolve().parent
APP = 'org.kova.HttpsProbe'


def library(kova, work, mode, *, activity=False):
    (work / 'src').mkdir()
    (work / 'kova.toml').write_text('name = "probe"\nversion = "0.1.0"\n')
    shutil.copy(HERE / 'https.kova', work / 'src/lib.kova')
    if activity:
        shutil.copy(HERE / 'activity.kova', work / 'src')
    output(kova, 'build', '--target=ios-arm64', *(['--release'] if mode == 'release' else []), cwd=work)
    return work / f'kova-out/ios-arm64/{mode}/Kova_probe.xcframework'


def build(kova, work, leaf):
    framework = library(kova, work, 'dev') / 'ios-arm64-simulator'
    app = work / 'Probe.app'
    app.mkdir()
    (app / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier=APP, CFBundleExecutable='Probe',
        CFBundlePackageType='APPL', CFBundleVersion='1', MinimumOSVersion='17.4', UIDeviceFamily=[1])))
    output('xcrun', '--sdk', 'iphonesimulator', 'clang', '-target', SLICES[1][2], '-F', framework,
           '-framework', 'Kova_probe', '-framework', 'Security', '-framework', 'CoreFoundation',
           '-o', app / 'Probe', '-x', 'c', '-', input=(HERE / 'https.c').read_text().replace(
               'LEAF_BYTES', ','.join(map(str, leaf))))
    output('codesign', '-s', '-', app)
    return app


def certificate(work, name, issuer=None, ca=False, expired=False, aia=None):
    def openssl(*args):
        return output(os.getenv('OPENSSL', 'openssl'), *args, cwd=work, stderr=subprocess.DEVNULL)
    openssl('req', '-new', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes',
            '-keyout', name+'.key', '-out', name+'.csr', '-subj', '/CN='+name)
    extensions = ('basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n' if ca else
                  'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n'
                  'extendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1\n')
    if aia:
        extensions += 'authorityInfoAccess=caIssuers;URI:'+aia+'\n'
    (work / 'extensions').write_text(extensions)
    key = ['-CA', issuer+'.pem', '-CAkey', issuer+'.key'] if issuer else ['-signkey', name+'.key']
    dates = ['-not_before', '20240101000000Z', '-not_after', '20240201000000Z'] if expired else ['-days', '30']
    openssl('x509', '-req', '-in', name+'.csr', *key, *dates, '-extfile', 'extensions', '-out', name+'.pem')
    return ssl.PEM_cert_to_DER_cert((work / (name+'.pem')).read_text())


def serve(work, stack, name=None, *, hits=None, body=b'ok'):
    class Server(ThreadingHTTPServer):
        request_queue_size = 256

        def handle_error(self, *args):
            pass  # A client that refuses the certificate hangs up.

        def get_request(self):
            request = super().get_request()
            if not name:
                hits.append('connect')
            return request

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if hits is not None:
                hits.append(self.path)
            self.send_response(200)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    server = stack.enter_context(Server(('127.0.0.1', 0), Handler))
    if name:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(work / (name+'.pem'), work / (name+'.key'))
        # Shake hands on each request's thread, so that many clients check the server at once.
        server.socket = ctx.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    Thread(target=server.serve_forever, daemon=True).start()
    stack.callback(server.shutdown)
    return ('https' if name else 'http')+'://127.0.0.1:'+str(server.server_port)+'/'


def run(kova, work, stack):
    hits = []
    root = work / 'root.der'
    root.write_bytes(certificate(work, 'root', ca=True))
    monitor = serve(work, stack, hits=hits, body=certificate(work, 'intermediate', 'root', ca=True))
    certificate(work, 'missing', 'intermediate', aia=monitor+'issuer.der')
    app = build(kova, work, certificate(work, 'valid', 'root'))
    certificate(work, 'expired', 'root', expired=True)
    good, expired, missing = (serve(work, stack, n) for n in ('valid', 'expired', 'missing'))
    # Same leaf, this time with its issuer. Serve it only after checking the missing case.
    with (work / 'missing.pem').open('ab') as chain:
        chain.write((work / 'intermediate.pem').read_bytes())
    complete = serve(work, stack, 'missing')
    with simulator() as device:
        output('xcrun', 'simctl', 'install', device, app)

        def check(cases):
            result = output('xcrun', 'simctl', 'launch', '--console', device, APP, *cases, timeout=90)
            print(result.strip(), flush=True)
            native = int(result.split('SecTrust: ')[1].split()[0])
            assert native in (0, 1), result
            assert f'read {good}: {200 if native else 1}\n' in result, result
            for url, status in cases.items():
                if status is None:
                    continue
                assert f'read {url}: {status}\n' in result, (url, status, result)

        # 1 means CertificateUntrusted, not a failure to connect or read.
        check({'https://example.com/': 200, good: 1, monitor+'control': 200})
        assert hits == ['connect', '/control'], hits
        result = output('xcrun', 'simctl', 'launch', '--console', device, APP, 'many', good, timeout=90)
        assert 'many: 200 answered\n' in result, result
        print('200 calls at once from the global queue all answered', flush=True)
        output('xcrun', 'simctl', 'keychain', device, 'add-root-cert', root)
        check({good: 200, good.replace('127.0.0.1', 'localhost'): 1, expired: 1, missing: 1, complete: 200})
        output('xcrun', 'simctl', 'keychain', device, 'reset')
        check({good: None})  # Compare with Security directly, even before restarting the simulator.
        # On iOS 27.2 even plain SecTrust still trusts this root after reset and reboot.
        # Erase just this throwaway device, then reinstall the very same app and retry.
        output('xcrun', 'simctl', 'shutdown', device)
        output('xcrun', 'simctl', 'erase', device)
        output('xcrun', 'simctl', 'bootstatus', device, '-b')
        output('xcrun', 'simctl', 'install', device, app)
        check({good: 1})
        time.sleep(1)
        assert hits == ['connect', '/control'], hits
        print('No issuer fetch; monitor saw only the control request.')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        run(Path(sys.argv[1]).resolve(), Path(tmp), stack)
