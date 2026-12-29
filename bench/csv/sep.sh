#!/bin/sh
set -eu
image=mcr.microsoft.com/dotnet/sdk@sha256:18f02aea0d72255a99c7477c33cd4455edc1aa2bc610ac60278fe56d0880d9ca
# Keep the caller's CPU set. Only the offline timer needs perf_event_open.
if [ "$1" = out/measure ]; then
    opts='--network=none --security-opt seccomp=unconfined'
else
    opts=''
fi
exec podman run --rm --cgroups=disabled --security-opt label=disable $opts \
    -v "$PWD:/csv:ro" -v "$PWD/out:/csv/out" -w /csv "$image" "$@"
