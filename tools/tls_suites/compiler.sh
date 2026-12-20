# Sourced before fetching inputs or changing the working directory.
here=$(cd "$(dirname "$0")" && pwd)
compiler=${1:-}
if [[ $compiler != /* || ! -f $compiler || ! -x $compiler ]]; then
  echo "${0##*/}: first argument must be an absolute path to an executable Kova compiler" >&2
  exit 2
fi
shift
verify=
if [[ ${1:-} == --internal-verify-lowered ]]; then
  verify=$1
  shift
fi

# Keep successful invocations in the suite log even when the harness captures both streams.
exec 9>&2
kova() {
  local command=$1
  shift
  local args=("$command" ${verify:+"$verify"} "$@")
  "$compiler" "${args[@]}" || return $?
  printf 'tls compiler: %s %s\n' "$compiler" "${args[*]}" >&9
}
