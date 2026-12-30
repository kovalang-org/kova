#!/usr/bin/env bash
# Run a command on a hosted Linux runner with a fresh Android device.
set -euo pipefail
export PATH="$ANDROID_HOME/platform-tools:$PATH"
export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/30.0.16248370"
export ANDROID_NDK_ROOT="$ANDROID_NDK_HOME"
sudo chmod a+rw /dev/kvm
# Cache only downloads. Verify even a cache hit, and extract into a fresh SDK tree.
repo=https://dl.google.com/android/repository
sdk="$RUNNER_TEMP/device"
image="$sdk/system-images/android-31/google_apis"
python3 tools/pinned.py <<EOF
a4405349d8a9c52136ab7861e5331dc40e85574bd91cb8889a298a2ff4c52e26 $repo/emulator-linux_x64-16970787.zip $sdk/downloads/emulator.zip
7e7081f5784e98dd391ddae52573a75bc1db17a2fd286cb20be46d3eec251f94 $repo/sys-img/google_apis/x86_64-31_r14.zip $sdk/downloads/image.zip
EOF
unzip -q "$sdk/downloads/emulator.zip" -d "$sdk"
mkdir -p "$image"
unzip -q "$sdk/downloads/image.zip" -d "$image"
export ANDROID_AVD_HOME="$RUNNER_TEMP/avd"
mkdir -p "$ANDROID_AVD_HOME/kova.avd"
printf "path=%s/kova.avd\ntarget=android-31\n" "$ANDROID_AVD_HOME" >"$ANDROID_AVD_HOME/kova.ini"
cat >"$ANDROID_AVD_HOME/kova.avd/config.ini" <<EOF
abi.type=x86_64
hw.cpu.arch=x86_64
hw.cpu.ncore=2
hw.ramSize=2048
image.sysdir.1=$image/x86_64/
disk.dataPartition.size=4G
EOF
export ANDROID_SERIAL=emulator-5554
adb start-server
"$sdk/emulator/emulator" @kova -port 5554 -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -feature -Vulkan >"$RUNNER_TEMP/emulator.log" 2>&1 &
pid=$!
trap 'kill "$pid" || :; grep -E "ERROR|FATAL" "$RUNNER_TEMP/emulator.log" || :' EXIT
for ((i=0; i<120; i++)); do
    kill -0 "$pid" || exit 1
    if adb shell getprop sys.boot_completed 2>/dev/null | grep -qx 1; then break; fi
    sleep 2
done
((i < 120))
adb shell 'getprop ro.product.cpu.abi; getprop ro.build.version.sdk; getconf PAGE_SIZE'
"$@"
