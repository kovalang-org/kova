"""End a command while the C compiler, linker, program or test is running."""
import os
from pathlib import Path
import signal
import subprocess as sp
import sys
import time

kova, work = map(Path, sys.argv[1:])
(work / 'src').mkdir()
(work / 'kova.toml').write_text('name = "pause"\nversion = "0.1.0"\n[c]\nsources = ["wait.c"]\n')
(work / 'c.h').write_text('void wait_here(void);\n')
(work / 'wait.c').write_text('''#include <stdio.h>
#include <unistd.h>
void wait_here(void) {
    FILE *f = fopen("ready", "w");
    fprintf(f, "%d\\n", getpid());
    fclose(f);
    sleep(15);
}
''')
(work / 'src/pause.kova').write_text('import c\n\n#c(blocks)\nfn main() {\n    c::wait_here()\n}\n')
(work / 'src/pause.test.kova').write_text('test "wait" {\n    main()\n}\n')
cc = work / 'compiler'
cc.write_text('''#!/bin/sh
case " $* " in
    *" -c "*) phase=compile ;;
    *" -o "*) phase=link ;;
    *) phase=other ;;
esac
if [ "$phase" = "$PAUSE" ]; then
    echo $$ > "$READY"
    exec sleep 15
fi
exec cc "$@"
''')
cc.chmod(0o755)
ready = work / 'ready'
for command in ['build', 'run', 'test']:
    for phase in ['compile', 'link'] + ([] if command == 'build' else ['running']):
        for sig in [signal.SIGINT, signal.SIGTERM]:
            print(command, phase, sig.name, flush=True)
            ready.unlink(missing_ok=True)
            env = dict(os.environ, CC=str(cc), READY=str(ready), PAUSE=phase, KOVA_CACHE='0')
            with sp.Popen([kova, command], cwd=work, env=env, start_new_session=True,
                          stdout=sp.PIPE, stderr=sp.PIPE) as p:
                for _ in range(1000):
                    if p.poll() is not None or (ready.exists() and ready.stat().st_size):
                        break
                    time.sleep(.01)
                if p.poll() is None and ready.exists():
                    # Ctrl-C reaches the command and its child; TERM goes to the command alone.
                    child = int(ready.read_text())
                    p.send_signal(sig)
                    if sig == signal.SIGINT:
                        os.kill(child, sig)
                out, err = p.communicate(timeout=6)
                assert p.returncode == -sig and b'unhandled:' not in out + err, (p.returncode, out, err)
