#!/usr/bin/env bash
# needs: cc:cc
# linux-only: huge pages by request, and the /proc files that show them
# The compiler's heap asks for huge pages (`hg` in its smaps) only where Linux has 1 GiB of free
# 2 MiB blocks when it starts. A C compiler it runs looks at it, and at what it inherited: the
# process's own policy untouched, and no option of the heap's in its environment.
set -euo pipefail
kova=$(realpath "$1")
cd "$3"
mkdir -p src/src
printf 'name = "huge"\nversion = "0.1.0"\n\n[c]\nsources = ["one.c"]\n' > src/kova.toml
printf 'int one(void) { return 1; }\n' > src/one.c
printf 'fn main() {\n}\n' > src/src/main.kova
cat > cc <<'E2'
#!/usr/bin/env bash
# The heap's 1 GiB mapping alone: on arm64 glibc asks for its own `[heap]` where that is big enough by chance.
awk '/^Size:/ {size = $2} /^VmFlags:/ && size >= 2 ^ 19 {print / hg( |$)/ ? "asks" : "never-asks"}' "/proc/$PPID/smaps" >> "$PROBE_OUT/heap"
grep '^THP_enabled:' /proc/self/status >> "$PROBE_OUT/policy"
env | grep '^MIMALLOC_' >> "$PROBE_OUT/environment"
exec cc "$@"
E2
chmod +x cc
export PROBE_OUT=$PWD
free_blocks() { awk '{for (i = 14; i <= NF; i++) n += $i * 2 ^ (i - 14)} END {print n + 0}' /proc/buddyinfo; }
# The free blocks can cross the line and back between the two counts, so a wrong answer is asked again.
for try in 1 2 3; do
    rm -f heap policy environment
    before=$(free_blocks)
    MIMALLOC_ALLOW_THP=1 CC=$PWD/cc KOVA_CACHE=0 "$kova" build --out-dir=. src || { echo "FAIL: the build, exit $?"; exit 1; }
    after=$(free_blocks)
    heap=$(sort -u heap) policy=$(sort -u policy) environment=$(sort -u environment)
    echo "try $try: free 2 MiB blocks: $before before, $after after; the heap: $heap; inherited: $policy, $environment"
    [[ $environment == MIMALLOC_ALLOW_THP=1 ]] || { echo 'FAIL: the environment a child sees'; exit 1; }
    [[ $policy =~ ^THP_enabled:[[:space:]]1$ ]] || { echo "FAIL: a child's huge-page policy"; exit 1; }
    if [[ $(getconf PAGESIZE) != 4096 ]] || ((before < 512 && after < 512)); then
        want=never-asks
    elif ((before >= 1024 && after >= 1024)); then
        want=asks
    else
        exit 0 # too close to tell which side it started on
    fi
    [[ $heap != "$want" ]] || exit 0
done
echo "FAIL: the heap should be: $want"
exit 1
