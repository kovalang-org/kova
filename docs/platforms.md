---
id: platforms
title: Building for Another Platform
section: tooling
summary: kova build --target=OS-ARCH for x86-64 and arm64 Linux, Apple-silicon macOS, Windows, Android, iOS and browsers, what each needs on the building machine, the targets line of kova.toml, kova check for any target, and where the outputs go
aliases: [target, cross, cross-compile, cross-compilation, platform, os-arch, goos, goarch, arm64, aarch64, macos, darwin, apple-silicon, windows, android, jni, ndk, kotlin, ios, xcode, xcframework, swift, powershell, antivirus, browser-wasm, raylib, emscripten]
---

# Building for Another Platform

- [Targets](#targets): Name a platform `os-arch`; `kova build --help` lists build targets and what each needs.
- [Windows](#windows): Build an executable and check what Windows needs.
- [Mobile Libraries](#mobile-libraries): Run work off the UI thread and handle a crash.
- [Android](#android): Call a Kova library from Kotlin (preview).
- [iOS](#ios): Call a Kova library from Swift (preview).
- [What a Package Is For](#what-a-package-is-for): `targets = ["linux-x86_64"]` in `kova.toml` names its targets.
- [Building](#building): Cross-build with `--target` and find the outputs.
- [Programs with C](#programs-with-c): C for another Linux needs `clang` and `ld.lld`, on Linux or a Mac; C for macOS needs a Mac.
- [A Page](#a-page): Write a greeting, run it in a browser and deploy it.
- [A Library for JavaScript](#a-library-for-javascript): Import a Kova library in a web app.
- [A raylib Game](#a-raylib-game): Draw and play with C.
- [Browser Limits](#browser-limits): What to do about `not-built`.
- [Checking](#checking): `kova check --target=OS-ARCH` checks for any target without building.
- [Tests and Runs](#tests-and-runs): Test on this machine or in a browser.
- [Blocked on Windows](#blocked-on-windows): Where to look for errors 225 and 4551.

## Targets

A target is named `os-arch`. Kova makes code for:

| Target | Platform |
|---|---|
| `linux-x86_64` | Linux on x86-64 |
| `linux-arm64` | Linux on arm64 (AArch64) |
| `macos-arm64` | macOS 15 or later on Apple silicon |
| `browser-wasm` | WebAssembly in a web page |
| `windows-x86_64` | Windows 11 or Windows Server 2025 or later on x86-64 |
| `windows-arm64` | Windows 11 or later on arm64 |
| `android-arm64` | Android 10 or later on arm64 (library preview) |
| `android-x86_64` | Android 10 or later on x86-64 (library preview) |
| `ios-arm64` | iOS 17.4 or later on arm64 devices and simulators (library preview) |

Without `--target`, a command builds for the machine it runs on, unless the package [says it is for others](#what-a-package-is-for). Only the macOS download includes the iOS libraries. Every download includes the other targets. To build for iOS, use a Mac with Xcode. A name that isn't one, such as `linux-amd64` or `darwin-arm64`, is an error that lists the valid names. `kova check` also takes `macos-x86_64`.

## Windows

To install or update Kova, run this in PowerShell:

```powershell
irm https://github.com/kovalang-org/kova/releases/latest/download/install.ps1 | iex
```

To uninstall, remove Kova's entry from your user `Path`, then delete `%LOCALAPPDATA%\Programs\kova`.

Cross-building with `kova build --target=windows-arm64` writes an `.exe` in `kova-out/windows-arm64/dev/`. For x86-64 use `--target=windows-x86_64`. A pure Kova program needs no other tools. For [DLLs](c-abi.md#linking), Windows C headers and programs with C, put the `bin` folder of llvm-mingw (UCRT) on `PATH`.

Windows builds do not support static libraries or `--sanitize`. For test reuse see `kova doc tests#cached-passes`.

Kova and the programs it builds are unsigned. SmartScreen may say “Windows protected your PC”. Smart App Control or your organisation may [block them](#blocked-on-windows), even on the PC that built them. Check the source of a download before running it.

## Mobile Libraries

On Android and iOS, the app calls a Kova library. There's no Kova `main`, `kova run` or `kova test` for either target.

Keep slow calls off the UI thread. Kova joins its tasks before the call returns. For work that spans UI events, make one long call on a background thread the app starts for it.

A panic ends the app process. Kova writes the message and source location to standard error. See [Android](#android) or [iOS](#ios) for how to read it.

## Android

Android support is a preview. Build a [mobile library](#mobile-libraries) for an app on Android 10 (API 29) or later.

On x86-64 Linux or an Apple silicon Mac, install **NDK (Side by side)** in Android Studio's SDK Manager under **SDK Tools**. Use a stable r28 or later. Set `ANDROID_NDK_HOME` to the version directory, the one containing `source.properties`. For example, with r30 on Linux:

```sh
export ANDROID_NDK_HOME="$HOME/Android/Sdk/ndk/30.0.16248370"
```

On a Mac the path normally starts with `$HOME/Library/Android/sdk/` instead. Kova also accepts `ANDROID_NDK_ROOT` if `ANDROID_NDK_HOME` is unset. Without either, it looks for the newest complete stable NDK under the SDK's `ndk/` directory. Set `ANDROID_HOME` if your SDK is elsewhere. Building with the Windows NDK is untested.

Start with an Android Studio **Empty Activity** project in Kotlin, package `com.example.tally`, minimum SDK 29. The example shows `42` on an arm64 phone or emulator. Work from the folder containing `app/`. Add `kova.toml`:

```toml
name = "tally"
version = "0.1.0"
targets = ["android-arm64", "android-x86_64"]
```

Create `src/tally.kova`:

```kova
export c fn tally_add(x: i32, y: i32) i32 {
    return x + y
}
```

Build the library and copy it where Gradle packages native libraries for this processor:

```sh
kova build --target=android-arm64 --release
out=kova-out/android-arm64/release
libs=app/src/main/jniLibs/arm64-v8a
mkdir -p "$libs"
cp "$out/libtally.so" "$libs/"
```

Kotlin calls C through the Java Native Interface (JNI). In `bridge.c`, include the header Kova wrote beside the library. The function name gives the package, class and method Kotlin calls:

```c
#include <jni.h>
#include "tally.h"

JNIEXPORT jint JNICALL Java_com_example_tally_MainActivity_add(
    JNIEnv *env, jobject self, jint x, jint y) {
    return tally_add(x, y);
}
```

Build that bridge with the NDK. On a Mac replace the first line with `host=darwin-x86_64`, even on Apple silicon.

```sh
host=linux-x86_64
cc="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$host/bin/clang"
"$cc" --target=aarch64-linux-android29 -shared -fPIC -I"$out" bridge.c \
    -L"$out" -ltally -o "$libs/libbridge.so"
```

Replace `MainActivity.kt` with:

```kotlin
package com.example.tally

import android.app.Activity
import android.os.Bundle
import android.widget.TextView

class MainActivity : Activity() {
    private external fun add(x: Int, y: Int): Int

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        System.loadLibrary("bridge")
        setContentView(TextView(this).apply {
            gravity = android.view.Gravity.CENTER
            text = add(19, 23).toString()
        })
    }
}
```

Select an arm64 device in Android Studio and click **Run**. Loading `libbridge.so` loads its dependency `libtally.so` too. For an x86-64 emulator repeat both builds with `android-x86_64` in the Kova command and output path, `jniLibs/x86_64` instead of `jniLibs/arm64-v8a` and `x86_64-linux-android29` as Clang's target.

Android normally discards standard error. To see a panic in a debug build, add this line in `onCreate` after `System.loadLibrary`: `java.io.FileOutputStream(filesDir.resolve("panic.txt")).use { android.system.Os.dup2(it.fd, 2) }`. This affects the whole process. Put the SDK's `platform-tools/` directory on `PATH`. After a crash, before restarting, run `adb shell run-as com.example.tally cat files/panic.txt`.

## iOS

iOS support is a preview. The app starts in Swift and calls a [mobile library](#mobile-libraries).

On an Apple silicon Mac, install Kova and Xcode with iOS support and a simulator runtime. In Xcode, create an **iOS App** named `Tally` with SwiftUI and Swift. Set the app's minimum deployment to iOS 17.4 or later. In the folder containing `Tally.xcodeproj`, add `kova.toml`:

```toml
name = "tally"
version = "0.1.0"
targets = ["ios-arm64"]
```

Create `src/tally.kova`. `export c fn` makes the function callable from Swift and C:

```kova
export c fn tally_add(x: i32, y: i32) i32 {
    return x + y
}
```

In Terminal, next to `kova.toml`, build for both the device and the simulator:

```sh
kova build --target=ios-arm64 --release
```

In the app target's **General** tab, under **Frameworks, Libraries, and Embedded Content**, click **+** and choose **Add Other > Add Files**. Select `kova-out/ios-arm64/release/Kova_tally.xcframework`. Reference it in place and choose **Do Not Embed**. Xcode links the code into the app. Run the same command again after editing the Kova source.

Replace `ContentView.swift` with:

```swift
import SwiftUI
import Kova_tally

struct ContentView: View {
    var body: some View {
        Text(String(tally_add(20, 22)))
    }
}
```

Select an iPhone simulator and click **Run**. The view shows `42`. If the linker asks for `x86_64`, select a specific simulator rather than **Any iOS Simulator Device** and set **Build Active Architecture Only** to **Yes** for Debug. Both slices are arm64.

Run from Xcode to see a panic's message and source location in the debug console. For C and other libraries, see [Linking](c-abi.md#linking). For HTTPS, see [HTTP and TLS](http-tls.md).

**Privacy manifest.** Kova doesn't supply `PrivacyInfo.xcprivacy`. The linker can remove unused calls. If the app still calls `stat`, `fstat`, `fstatat`, `lstat` or `getattrlist`, even to read a file's size or type, declare `NSPrivacyAccessedAPICategoryFileTimestamp` in the manifest's `NSPrivacyAccessedAPITypes` array. For each use, choose an [approved reason](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api) that fits, such as `C617.1` for files in the app container, app group container or the app's CloudKit container, or `3B52.1` for files the user specifically granted access to. Check [all categories](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype). If no reason applies, remove the use.

If you distribute a third-party SDK, declare its use in its own manifest. The wrapper reason `0A2A.1` doesn't cover the SDK's internal use. Copy the XCFramework out of `kova-out` before adding the manifest to both `.framework` directories: rebuilding replaces the original. Choose **Embed & Sign** to deliver the resources.

## What a Package Is For

A package that works on some platforms only says so at the top of its `kova.toml`:

```toml
name = "tray"
version = "0.1.0"
targets = ["macos-arm64"]
```

- The package is for the targets listed and no others. Without the line it doesn't say, and builds for any target.
- Each item is one of the names above, `macos-x86_64` included. An unknown name, a name listed twice and an empty list are errors (`manifest-value`).
- Without `--target`, a command builds for this machine if the line lists it. If it doesn't and lists one target, the command takes that one: on Linux, `kova check` checks `tray` for macOS and `kova build` writes `kova-out/macos-arm64/dev/`. If it lists several, pass `--target` (`package-target`). `kova run` and `kova test` take this machine's target or `browser-wasm`.
- `--target` with a target the line leaves out is an error (`package-target`). Add the target to the line if the package works there.
- A dependency must be for every target your package lists, or, if your package has no line, for the one being built. If its own `targets` leaves one out, the error (`package-target`) names both lines. A dependency without the line is accepted, and a name in its line that this `kova` doesn't know is ignored.

Select files by OS (`main.linux.macos.kova`, `main.browser.kova`) or exact target (`fast.linux-arm64.kova`), never by `unix` or `arm64`. Android is not Linux and iOS is not macOS.

- List `targets` if you select a non-test file in `src/`. For tests and programs under `cmd/` the line is optional. When present, every word must match at least one listed target.
- A program in `cmd/` with no source for a target isn't built there. Asking for it by name is an error. If even one helper file applies, the program needs a `main` there too. Give its tests the same target words: a test for a target without the program is an error.
- See [File Names](modules.md#file-names) for the rules on declarations and `pub`.

To compile or link [C](c-abi.md#linking) for only some targets, give a `targets` line and use an OS or an exact target from that line: `[c.linux]` adds to `[c]` for both Linux architectures if listed, `[c.linux-arm64]` only for arm64. Write `[c.macos]`, not `[c.darwin]`. There is no `[c.unix]` or `[c.arm64]`: list each OS or exact target separately. A table for a target known only to a newer compiler is ignored when you use that package as a dependency.

## Building

```sh
kova build --release --target=macos-arm64
scp kova-out/macos-arm64/release/app mac:
```

- Only a different target adds `OS-ARCH` to the output path. Naming this machine with `--target` still writes into `kova-out/<mode>/`. `--out-dir=DIR` writes into `DIR`, as for any build.
- For a native program without C, exports or sanitizers, Kova uses its own linker. On Linux it writes a static executable. A macOS program links only the system library every Mac has and is signed as Apple silicon requires, so a copy runs as it is.
- A C library for Linux or macOS (`lib<name>.a` and `lib<name>.so`, or `lib<name>.dylib` on macOS) and `--sanitize` builds are made on a machine of their target, which has their C compiler, C library and sanitizer runtimes; for another target they are an error that says so. For `windows-x86_64` or `windows-arm64`, an install with the Windows runtime and llvm-mingw can [build a DLL](c-abi.md#linking) on Linux, macOS or Windows.

## Programs with C

A program that imports `c` or lists C sources, libraries or macOS frameworks needs a C toolchain for its target (`kova doc c-abi#linking`).

- **Another Linux:** Clang compiles the C, and LLD links it with the C library `kova` carries into a static executable, so `clang` and `ld.lld` must be on the `PATH` (packages `clang` and `lld`); `$CC` may name another Clang. On a Mac, Apple's `clang` serves, and `ld.lld` comes from Homebrew's `lld` (`brew install lld`), which Xcode lacks. A `[c] libs` library has no copy for another target, so a program that links one is built on a machine of its target.
- **Windows:** Use [llvm-mingw with the UCRT](c-abi.md#linking) on the machine doing the build.
- **macOS:** Apple's linker links it, on a Mac. From Linux the build is an error that says to build it on a Mac.
- **A browser:** Put `emcc` from the [Emscripten SDK](https://emscripten.org/docs/getting_started/downloads.html) on the `PATH`. It compiles and links the C, whatever `CC` names. Build any libraries in `[c] libs` with it too.

For example, to link a static build of raylib with the GLFW desktop backend on a Mac, include `"macos-arm64"` in `targets` above the tables in `kova.toml` and add:

```toml
[c.macos]
libs = ["raylib"]
frameworks = ["Cocoa", "IOKit", "CoreVideo", "OpenGL"]
```

Use the [frameworks](c-abi.md#linking) your build of raylib needs. If you installed it outside the default paths, point `CPATH` at the directory containing `raylib.h` and `LIBRARY_PATH` at the one containing `libraylib.a`:

```sh
CPATH=/opt/raylib/include LIBRARY_PATH=/opt/raylib/lib kova run
```

## A Page

`kova build --target=browser-wasm` builds for a page. If the package also has a command-line program, build just the page: `kova build --target=browser-wasm cmd/game`. A root build checks both and rejects `main(args: []String)` in the browser. Read page query parameters in JavaScript instead.

Only a program with C needs Emscripten. For each example, start in an empty folder, make a `src/` directory and write this `kova.toml`, changing `hello` to the example's name:

```toml
name = "hello"
version = "0.1.0"
targets = ["browser-wasm"]
```

For `hello`, use [std::browser](javascript.md#the-page) to put a greeting on the page:

```sh
cat > src/hello.kova <<'KOVA'
import std
import std::browser

fn main(io: std::Io) {
    browser::at("body", io).set_text("Hello from Kova!", io)
}
KOVA
kova run
```

```text
$ kova run
serving http://127.0.0.1:24135/ until Ctrl-C
```

- Paste the address it prints into your browser to see `Hello from Kova!`. Links from other sites are refused. What the program prints, a panic, and an error that nobody caught show in the terminal too.
- Reload the page after an edit: the program is built again first. If it has errors, they are in the terminal.
- The package’s path picks the port. Moving the folder or running a second copy can change the address, so the browser sees different storage. Renaming the package in `kova.toml` doesn’t change it.
- Only this machine can open it. Other local users can too. Ports can be reused, so use a separate browser profile for a page you don’t trust.
- A page has no arguments, so `--` is an error. A [library for JavaScript](javascript.md#the-module) has no program: import its `app.js` in a page of yours.

### Deploying a Page

Stop the server with Ctrl-C, then build the page:

```sh
kova build --release --out-dir=dist
```

Use a new folder. Copy the whole folder to a web server: open the HTTP or HTTPS address, not `index.html` as `file://`. Browsers can block modules loaded from files. Serve `.js` as JavaScript and `.wasm` as `application/wasm`.

Without `--out-dir`, `kova build --release` writes the page into `kova-out/browser-wasm/release/`: `index.html`, `app.js`, the program (`app.wasm`, or `app.c.js` with C) and the files of `web/`. A program in `cmd/NAME/` stands in a folder `NAME/`. A build lists the files it wrote but doesn't delete old files. `kova run` uses a fresh folder each time.

### Your Own HTML and Assets

Put a page's own files into the folder `web/` beside `kova.toml`:

```text
kova.toml
src/game.kova
web/index.html
web/star.png
```

- `web/index.html` is the page. It starts the program with `<script type="module" src="app.js"></script>`; for C that draws, put a `<canvas id="canvas"></canvas>` before it. Without an `index.html` there is a plain page.
- C opens the files by the same path as on a desktop, as `web/star.png`: all of `web/` is loaded before `main` starts.
- Files and folders whose names start with a dot are left out. A symbolic link is an error, and so are the names reserved for the program and its runtime: `app.js`, `app.wasm`, `app.c.js`, `browser.mjs` and `js`. Use exactly `index.html` for the page. These names are reserved even with different capital letters.

## A Library for JavaScript

In `score`, write `src/score.kova` without a `main`:

```kova
export js fn double(n: u32) u32 {
    return n * 2
}
```

Build the [library](javascript.md#the-module) and use it in a small app. The build writes `app.js`, `app.wasm` and `app.d.ts`, not a page. Supply your own `index.html`:

```sh
kova build --release --out-dir=site
cat > site/index.html <<'HTML'
<!doctype html><body>
<script type="module">
import { instantiate } from "./app.js";
const score = await instantiate();
document.body.textContent = score.double(21);
</script>
HTML
python3 -m http.server --bind 127.0.0.1 --directory site 8000
```

Open `http://127.0.0.1:8000/` to see `42`. Stop the server with Ctrl-C.

## A raylib Game

In `aim`, add these lines to `kova.toml`:

```toml
[c]
libs = ["raylib.web"]
```

Activate the [Emscripten SDK](https://emscripten.org/docs/getting_started/downloads.html). Put a fresh [raylib source tree](https://github.com/raysan5/raylib) in `../raylib` and build its web library:

```sh
make -C ../raylib/src PLATFORM=PLATFORM_WEB GRAPHICS=GRAPHICS_API_OPENGL_ES3
export EMCC_CFLAGS="-L$PWD/../raylib/src -sUSE_GLFW=3 -sMIN_WEBGL_VERSION=2 -sMAX_WEBGL_VERSION=2"
```

This build uses WebGL 2. For `c.h`, copy `../raylib/src/raylib.h` and append `#include <emscripten.h>`, or use just these declarations:

```c c.h
#include <stdbool.h>
typedef struct Color { unsigned char r, g, b, a; } Color;
void InitWindow(int width, int height, const char *title);
void BeginDrawing(void);
void ClearBackground(Color color);
void DrawRectangle(int x, int y, int w, int h, Color color);
void EndDrawing(void);
int GetMouseX(void);
Color GetColor(unsigned int hex);
void emscripten_set_main_loop_arg(void (*frame)(void *), void *arg, int fps, bool simulate);
void emscripten_cancel_main_loop(void);
bool WindowShouldClose(void);
void SetTargetFPS(int fps);
```

In `src/aim.kova`, choose one loop:

- **`play`: a frame callback** needs WebAssembly SIMD but not JSPI (Chrome 91, Firefox 89, Safari 16.4 or later). With `0, false`, the browser sets the pace and `main` returns. `frame` can't wait. This example reads the mouse each frame. For state that lasts between frames, pass a pointer to a `static` object in C instead of `null`, never a pointer to a local of `main`. Close the tab to stop, or call `c::emscripten_cancel_main_loop()` from `frame` to stop drawing.
- **`play_waiting`: a loop that waits** needs JavaScript Promise Integration (JSPI: Chrome 137, Firefox 153, Safari 27 or later). Here raylib gives the page a turn in `WindowShouldClose`. Without JSPI the page loads, but the first wait ends the program with an error.

```kova
import c

#c(thread_bound)
pub fn play() {
    c::InitWindow(320, 200, "Aim")
    c::emscripten_set_main_loop_arg(frame, null, 0, false)
}

#c(thread_bound)
pub fn play_waiting() {
    c::InitWindow(320, 200, "Aim")
    c::SetTargetFPS(60)
    for !c::WindowShouldClose() {
        frame(null)
    }
}

#c(thread_bound)
c fn frame(_: ?AnyPtr) {
    c::BeginDrawing()
    c::ClearBackground(c::GetColor(0x182336ff))
    c::DrawRectangle(c::GetMouseX() - 20, 0, 40, 200, c::GetColor(0xffc040ff))
    c::EndDrawing()
}
```

Add `fn main() { play() }` or `fn main() { play_waiting() }`. Run `kova run`, open the address it prints and move the mouse to move the stripe. Keep `EMCC_CFLAGS` set when you [build to deploy](#deploying-a-page).

For a release build with C, `kova` asks Emscripten to keep large functions separate so the browser can optimise them between frames. If you set `-sBINARYEN_EXTRA_PASSES` in `EMCC_CFLAGS`, your setting replaces that request. If the linker reports that it doesn't know the setting or the inlining option, `kova` retries without its request, keeping your flags.

## Browser Limits

- `not-built`: A [JavaScript library](javascript.md#the-module) cannot use C. Write the C part in Kova or move it to a separate program.
- A browser target produces neither a native C library nor sanitized code. Use a native target for those.

## Checking

A package check parses and formats even the files for other targets. It checks names and types only for the selected target and lists the unchecked targets on stdout. Automatic types and call marks follow the selected target too: check each target after changing shared code. For packages with target-specific files, `kova doc` names the target it shows. Rename refuses if the name occurs in a file it didn't check.

`kova check --target=OS-ARCH` checks a package as it would build for that target: the same rules, with the C types of that target. A module whose `c.h` includes the C library's headers is checked only where `kova` has that target's headers: it has those of every Linux target, on Linux and on a Mac, macOS's on a Mac alone, Windows' where a MinGW-style Clang is installed, Android's with the [NDK](#android), iOS's with Xcode, and a browser's where the Emscripten SDK is. Without macOS or iOS headers such modules are left out with a note naming them. `kova check --target=ios-arm64` works on any host for pure Kova. With C it checks the device and simulator separately.

`browser-wasm` is the one target whose sizes have 32 bits: `usize` and `isize` hold what a `u32` and an `i32` do there, so a length times a large number can overflow. In a package whose `targets` lists it, a size written as a number must fit 32 bits in every check (`literal-range`): write `usize.MAX` for the last value, or use `u64`.

C for `browser-wasm` is Emscripten's: a pointer, `size_t` and `long` take 4 bytes there. A `c.h` that includes only headers `kova` has, as `<stddef.h>` and `<stdint.h>`, needs nothing else. For the C library's headers `kova` asks the `emcc` on the `PATH` where they are; without one the error (`c-header`) says how to install the [Emscripten SDK](https://emscripten.org/docs/getting_started/downloads.html), and no module is left out. A struct that holds a `long double` crosses only by its address.

For a [Windows program with C](c-abi.md#linking), unpack [llvm-mingw](https://github.com/mstorsjo/llvm-mingw/releases/tag/20261215) with the UCRT and add its `bin` to `PATH`. Kova tries `CC`, then `x86_64-w64-mingw32-clang` (`aarch64-…` for `windows-arm64`) and `clang` on `PATH`. A check alone can also use another Clang with MinGW-w64 headers, including `CC="zig cc"`. Without headers the check reports `c-header`; it doesn't skip the module.

What a page can't have is an error where it is used (`target-lacks`):

```text
error[target-lacks]: `fs::FileReader.open` isn't available on `browser-wasm`: a page has no files
```

- That is files, standard input, sockets and servers, processes, the terminal, the environment and `main`'s `args`, signals (`Stop.on`), simulated worlds (`testing::World`), and in `std::crypto` whatever works with a secret key: `AeadKey`, `hmac`, `hkdf`, key exchange and `constant_time_equal`. Hashes, passwords, `PublicKey.verify` and `std::random` are there, and so is all other code of `std`.
- `kova doc` says it of each function, as `kova doc fs::FileReader.open` does.
- A use in a dependency is an error only if your package leads to it, and is told on your line that does. Keep code that needs the desktop in a package of its own, which the page's package doesn't use.

Tasks, channels, locks and `time::sleep` work in a page as on a desktop, on the page's one thread:

- Waiting needs a browser with WebAssembly's JavaScript Promise Integration: Chrome 137, Firefox 153, Safari 27, or later. A program that never waits runs in older ones too; one that does ends there with an error that says so.
- `io.cpu()` tasks take turns on that thread too, so a `taskgroup (cpu)` is no faster than a loop. The page draws and answers between tasks and while they wait. A single long computation holds it: split the work into tasks, or ask `cpu.cancelled()` in a loop of a task, which gives the page a turn every few milliseconds.
- Up to 1,500 tasks can wait at once, and one more is a panic: `limit: n` on a `taskgroup` keeps fewer.
- A task has at least 128 KiB for its locals, and C that it calls at least 64 KiB. Keep a large array on the heap, in a `List`.

## Tests and Runs

`kova run --target=browser-wasm` serves [a page](#a-page). `kova test --target=browser-wasm` runs [tests in a browser](tests.md#tests-in-a-browser) on this machine. With `targets = ["browser-wasm"]`, `kova test` does the same. For another native platform that supports programs, build the program with `kova build --target=OS-ARCH`, copy it to a machine of that target and run it there; run the tests with `kova test` on such a machine.

## Blocked on Windows

Windows can block a new program even on the PC that built it. This includes the temporary programs `kova run` and `kova test` start.

- **Error 225:** Check your antivirus alerts or Windows Security > Protection history. Look there too if a file disappears between building and running it. If you think Microsoft Defender flagged a safe file by mistake, you can [ask Microsoft to review it](https://www.microsoft.com/en-us/wdsi/filesubmission). Only submit files you have permission to share.
- **Error 4551:** A Windows policy blocked the program. Check Windows Security > App & browser control or ask your administrator which policy applies. [Smart App Control](https://learn.microsoft.com/en-us/windows/apps/develop/smart-app-control/overview), for example, may not recognize a new program or be able to verify its publisher if it's unsigned.

If you distribute a program, [sign the executable](https://learn.microsoft.com/en-us/windows/win32/seccrypto/using-signtool-to-sign-a-file) with a trusted code signing certificate to identify yourself as its publisher. Signing `kova.exe` doesn't sign the programs it builds.
