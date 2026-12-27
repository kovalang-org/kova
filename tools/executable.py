"""Stage programs that may be launched immediately, even in a threaded runner."""
import subprocess
import sys


def copy_executable(source, target):
    # Only the child opens the destination for writing. Otherwise a concurrent
    # fork can keep the writer alive until exec, and Linux refuses our launch
    # with ETXTBSY even after we close the file.
    if isinstance(source, (bytes, bytearray)):
        subprocess.run(['/usr/bin/tee', target], input=source, stdout=subprocess.DEVNULL, check=True)
        target.chmod(0o755)
    else:
        # Clone on APFS: replacing the inode also avoids reusing a cached
        # code signature when a different program ran at the same path.
        flags = '-cp' if sys.platform == 'darwin' else '-p'
        subprocess.run(['/bin/cp', flags, '--', source, target], check=True)
