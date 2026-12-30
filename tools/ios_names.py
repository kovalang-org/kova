#!/usr/bin/env python3
"""Check that iOS's archives ask the system only for names that Apple's public headers declare.

  tools/build_darwin.py --ios OUT && tools/ios_names.py OUT    # on a Mac with Xcode

A declaration alone isn't enough: a public header may itself include private declarations. Keep the public names
we use here, check that taking their addresses compiles at our deployment target, then compare the resulting linker
names with each archive's imports, weak ones too. Check a new name in Apple's public API before adding it.
This doesn't predict App Store approval.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

from build_darwin import IOS

HEADERS = """
CoreFoundation/CoreFoundation.h Security/Security.h
CommonCrypto/CommonRandom.h crt_externs.h dirent.h errno.h fcntl.h fenv.h langinfo.h mach/mach.h math.h netdb.h
os/os_sync_wait_on_address.h poll.h pthread.h sched.h signal.h stdio.h stdlib.h string.h strings.h sys/attr.h
sys/event.h sys/file.h sys/mman.h sys/resource.h sys/socket.h sys/stat.h sys/sysctl.h sys/uio.h time.h unistd.h
""".split()
PUBLIC = """
CFArrayAppendValue CFArrayCreateMutable CFArrayGetCount CFArrayGetValueAtIndex CFDataCreate CFDataGetBytePtr
CFDataGetLength CFDateCreate CFRelease CFStringCreateWithBytes kCFAbsoluteTimeIntervalSince1970 kCFTypeArrayCallBacks
SecCertificateCopyData SecCertificateCreateWithData SecPolicyCreateSSL SecTrustCopyCertificateChain
SecTrustCreateWithCertificates SecTrustEvaluateWithError SecTrustSetNetworkFetchAllowed SecTrustSetVerifyDate
CCRandomGenerateBytes _NSGetEnviron __error __stderrp __stdoutp _exit abort accept alarm atoi bind bzero calloc chmod
clock_gettime close closedir connect dirfd exit fchmod fcntl fdopendir fegetround flock fmod fmodf fprintf fputs
free freeaddrinfo fstat fstatat fsync ftruncate futimens getaddrinfo getattrlist getcwd getenv getpeername getpid
getrlimit getrusage getsockname getsockopt isatty kevent kill kqueue linkat listen lstat mach_port_deallocate
mach_port_type mach_task_self_ mach_thread_self madvise malloc memchr memcmp memcpy memmove memset memset_s mkdir
mkdirat mkdtemp mmap mprotect munmap nl_langinfo open openat os_sync_wait_on_address os_sync_wait_on_address_with_timeout
os_sync_wake_by_address_all os_sync_wake_by_address_any poll pread pthread_atfork pthread_attr_destroy pthread_attr_init
pthread_attr_setdetachstate pthread_attr_setstacksize pthread_create pthread_get_stackaddr_np pthread_get_stacksize_np
pthread_join pthread_key_create pthread_key_delete pthread_kill pthread_mutex_destroy pthread_mutex_init pthread_mutex_lock
pthread_mutex_trylock pthread_mutex_unlock pthread_once pthread_self pthread_setspecific pthread_sigmask pwrite qsort
read readdir readlink readlinkat realpath recv rename renameat renameatx_np rmdir sched_yield send setrlimit setsockopt
shutdown sigaction sigaltstack signal sleep snprintf socket stat strchr strcmp strlen strrchr strstr strtol strtoull
symlink sysconf sysctl task_info unlink unlinkat utimensat vm_read_overwrite write writev
""".split()
# Exact linker names emitted for TLS, stack checks, checked copies, image teardown, division and section bounds.
COMPILER = set("""
__tlv_bootstrap ___stack_chk_fail ___stack_chk_guard ___chkstk_darwin ___memcpy_chk ___memmove_chk ___memset_chk
___cxa_atexit ___dso_handle ___udivti3 section$start$__TEXT$__kova_pc section$end$__TEXT$__kova_pc
""".split())


def undefined(sdk, path):
    """Apple nm's portable format reports weak imports as U too. Only our definitions can satisfy internal uses."""
    listed = subprocess.check_output(['xcrun', '--sdk', sdk, 'nm', '-g', '-P', path], text=True)
    wanted, given = set(), set()
    for line in listed.splitlines():
        if not line or line.endswith(':'):
            continue
        name, kind, _, _ = line.split()
        if kind in ('U', 'w', 'v'):
            wanted.add(name)
        elif kind not in ('T', 'D', 'S', 'C', 'B', 'A', 'W', 'V'):
            raise SystemExit(f'{path}: unexpected nm output: {line}')
        elif name.startswith('_kova_'):
            given.add(name)
    return wanted - given


def public_names(sdk, target):
    """Use the SDK's spelling, including any suffix such as realpath's $DARWIN_EXTSN."""
    source = '\n'.join([*(f'#include <{header}>' for header in HEADERS), *(f'#undef {name}' for name in PUBLIC),
                        'const void *names[] = {', *(f'    (const void *)&{name},' for name in PUBLIC), '};', ''])
    with tempfile.TemporaryDirectory() as tmp:
        made = Path(tmp) / 'names.o'
        subprocess.run(['xcrun', '--sdk', sdk, 'clang', '-target', target, '-std=gnu11', '-fno-builtin',
                        '-Werror=unguarded-availability', '-xc', '-', '-c', '-o', made], input=source, text=True, check=True)
        return undefined(sdk, made) | COMPILER


def main(out):
    failed = False
    for name, (sdk, target) in IOS.items():
        archives = sorted((out / name).glob('*.a'))
        if not archives:
            raise SystemExit(f'no archives in {out / name}: tools/build_darwin.py --ios {out}')
        names = set().union(*(undefined(sdk, path) for path in archives))
        print(f'{name}: {len(names)} names of the system: {" ".join(sorted(names))}')
        problems = sorted(names - public_names(sdk, target)) if names else ['the archives name nothing of the system']
        for problem in problems:
            print(f'{name}: not in the public names: {problem}')
        failed |= bool(problems)
        print(f'ios names: {name}: {"failed" if problems else "all public"}')
    return failed


if __name__ == '__main__':
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    sys.exit(main(Path(sys.argv[1])))
