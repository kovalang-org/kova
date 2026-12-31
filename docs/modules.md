---
id: modules
title: Modules and Packages
section: language
summary: Directory modules, imports, pub and public visibility, kova.toml, git dependencies, and file names
aliases: [version, kova_toml, module, package, import, use, pub, public, private, visibility, toml, manifest, deps, dependency, git, hash, cache, layout, file name, attach]
section_aliases:
  modules: ["attach", "extension"]
  visibility: ["private"]
---

# Modules and Packages

- [Modules](#modules): A package directory holds one module per source directory, not per file.
- [Imports](#imports): An `import` binds a module name, not an item.
- [Visibility](#visibility): `pub` exposes a name; `public` exposes submodules to other packages.
- [Packages](#packages): Put package settings at the top of `kova.toml`, not in `[package]`.
- [Dependencies](#dependencies): Use a path for live local edits or Git for a tagged, hashed dependency.
- [Prereleases](#prereleases): Publish `2.0.0-rc.1` before `2.0.0`; `kova add` takes one only when asked for.
- [Local Git Dependencies](#local-git-dependencies): Use a `file://` Git URL to test a tag before publishing it.
- [File Names](#file-names): Name source files and module directories in `snake_case`.

A module is a directory. Imports name modules, never items. A package is `kova.toml` plus `src/`, with git dependencies pinned by content hash and no lockfile or build script.

## Modules

- In a package source directory, the `.kova` files form one module and share one namespace. No file-private scope.
- Cycles are fine inside a module. Modules can't import each other in a circle (`import-cycle`).
- In a package, the files directly in `src/` are the root module, imported by the package's name; `src/net/http/` is `<package>::net::http`. Sibling files `src/price.kova` and `src/tax.kova` can call each other's functions without imports; `import shop::tax` would look for a directory, not a file. A standalone `.kova` file shares its module only with its matching `.test.kova` file, including any target words: `tool.linux.kova` pairs with `tool.linux.test.kova`.
- A file's top level holds declarations and constants only: importing runs no code, and there are no mutable globals.
- `attach`: a function whose first parameter's bare type is a struct or enum of the same module is declared on that value, `fn (r: Rect).area() u32`, not `fn area(r: Rect) u32`. This rule excludes `?Rect`, `[]Rect` and `List<Rect>`, functions already declared on another type (such as `fn Line.new(a: Rect) Line`), `c fn`, `export c fn` and `export js fn`.
- Only the module that declares a type attaches functions to it (`foreign-attach`). No extension methods on built-in types either (`extension`).
- Names, casing, `::` vs `.`: `kova doc syntax#naming`.

## Imports

- `import std::path` binds the last segment: write `path::clean`, not `std::path::clean` (`module-path`). Types and interfaces follow the same rule: `import std::http` gives `http::Request`, and `import std::serde` gives `implements serde::Serialize`.
- Imports go at the top of each file and apply to that file only. An unused import is a warning in dev and an error with `--release` (`unused-import`).
- Rejected: `import std::testing::expect` (`import-member`), `import std::fs::*` (`import-names`), `import ./util` (`import-path`), `use` (`use-import`), `pub import` (`misplaced-pub`: no re-exports).
- `as` is allowed only when two imports in the file share a last segment: `import shop::old::util as old_util` (else `import-alias`). `std::ptr` and `c` never take an alias.
- `String`, `List<T>`, `Map<K, V>` and `Set<T>` need no import. Other types at the root of `std` are written `std::Name` and need `import std`: `std::Io`, `std::Duration`, `std::Error` (`missing-import`).
- `import c` binds the package's `c.h`: `kova doc c-abi#calling-c`.
- `import js` binds the package's `js.js`: `kova doc javascript#calling-javascript`.
- Neither modules nor packages can be named `std`, `c`, `io`, `cpu` or `ptr`. Modules also reserve [`kova_toml`](#the-packages-own-version) (`module-name`); packages reserve `js` and `testdata`.

After a lowercase name, `<` is a comparison unless what follows is shaped like a type argument list and no operand follows the closing `>`. For example, `both(a < MAX_N, MAX_N > b)` is two comparisons, not a generic call.

## Visibility

| Written | Visible to |
|---|---|
| nothing | its own module |
| `pub` | every module of the package |
| `pub`, in the root module or a module listed in `public` | other packages too |
| `export c` | C callers: `kova doc c-abi#exports` |
| `export js` | JavaScript in a page: `kova doc javascript` |

- `pub` goes on `fn`, `iterator`, `struct`, `enum`, `interface`, `const`, `type` and struct fields. Enum variant fields and interface functions take the visibility of their enum or interface; `pub` there is `misplaced-pub`.
- Using a name without `pub` from another module is `private`; the fix names the line to mark.
- A struct literal compiles only where every field is visible (`private-field`): one private field means outside callers use a constructor.
- A visible declaration can't expose a type or interface without `pub` in a signature, `pub` field, `pub` type alias, constraint or `extends` (`private-in-pub`). `pub` fields and functions of a non-`pub` type are exempt: nobody outside sees them.

```kova error[private-in-pub]
struct Coin {
    value: u32,
}

pub fn mint(value: u32) Coin {
    return Coin{ value: value }
}
```

## Packages

Run `kova init shop` to start a package, or `kova init` in a directory of loose sources to adopt them. It doesn't add a `main` to adopted files, so a library stays a library. See `kova doc cli#init` for naming and refusal rules.

```text
shop/
  kova.toml
  c.h                 optional: C declarations for `import c`
  js.js               optional: JavaScript functions for `import js`
  js/                 what `js.js` imports
  src/
    shop.kova         root module, imported as `shop`; fn main here is optional
    shop.test.kova    tests sit beside the code
    money/
      money.kova      module `shop::money`
  cmd/
    example/
      main.kova       program `example`, with its own fn main
      main.test.kova
      testdata/       fixtures for this program's tests
  vendor/
    fold.c            optional: extra C source named in [c]
prices/               sibling library package used in [deps]
  kova.toml
  src/
    price.kova        no fn main
```

Here is the complete `shop/kova.toml`. Keys like `name` go at the top level, not in a `[package]` table. The same manifest works for a program or a library; the source decides which.

```toml
name    = "shop"
version = "1.4.0"
public  = ["money"]
targets = ["linux-x86_64", "linux-arm64", "macos-arm64"]

[deps]
prices = { path = "../prices" }

[c]
libs    = ["m"]
sources = ["vendor/fold.c"]
```

- Keys: `name` (snake_case, the root module's import name), `version` (`"X.Y.Z"`, no leading zeros, or a [prerelease](#prereleases) such as `"X.Y.Z-rc.1"`), `public`, `targets`, `[deps]`, `[c]` and its per-target tables such as `[c.linux]` (`kova doc c-abi#linking`) and `[release]` (`kova doc cli#release-settings`).
- `public` lists the modules below the root that other packages may import; the root module is always public.
- `targets` lists the platforms the package is for (`kova doc platforms#what-a-package-is-for`). It is required for per-target C tables. Otherwise leave it out unless the package is for some platforms only.
- A program reads the version from there, so that it is written once: `import shop::kova_toml`, then `kova_toml::VERSION`. See [the package's own version](#the-packages-own-version).
- A `.kova` file beside `kova.toml` is `package-layout`: code lives in `src/`.
- `fn main` in the root module makes the package a program. Without it the package is a library, and also a C library if it has an `export c fn`, in any module. On `browser-wasm`, `export js fn` makes a JavaScript library (`kova doc cli#build-outputs`).
- Each `cmd/<name>/` is a separate program with its own `fn main` and tests. Its name follows the module naming rules. It may be the package's name, so a library and its command share one name, if the root module has no `fn main`: with one, both would build the same executable (`program-name`). Put the program's files directly in its directory; only `testdata/` may be a subdirectory.
- For example, `cmd/example/` can import `shop` and `shop::money` when `money` is in `public`. It sees only their `pub` names, just as a dependent package does. Unlike one, it can import [`shop::kova_toml`](#the-packages-own-version). It also sees `std`, the package's `[deps]` and the package's `c.h` through `import c`.

### The package's own version

Every package has a module `kova_toml` with one constant, `VERSION`: the `version` in its `kova.toml`, a `String`. Don't write the version a second time in the source.

```text
import shop::kova_toml
import std
import std::stdout

fn main(io: std::Io) !std::IoError {
    try stdout::print("shop ${kova_toml::VERSION}\n", io)
}
```

- Any module of the package can import it, a test and a program in `cmd/` too. The value is fixed when the program is built.
- A library reads its own version, never that of the program that uses it. Other packages can't import `prices::kova_toml` (`private-module`), and `public` can't list it (`manifest-value`). A library that wants to tell its version has a constant for it: `pub const PRICES_VERSION: String = kova_toml::VERSION`.
- The name is taken: a directory `src/kova_toml/` is `module-name`. A single `.kova` file outside a package has no such module.

## Dependencies

From anywhere in the package that will use the library, give `kova add` its Git URL. The command takes the dependency's name from its manifest and writes the `[deps]` line, hash included. Commit the resulting `kova.toml`.

```text
kova add https://example.com/json          # add the newest release (tag vX.Y.Z)
kova add https://example.com/json@2.1.0    # add a specific version
kova add json                              # upgrade within the major version
kova add json@3.0.0                        # ask for this version
kova add json@3.1.0-rc.1                   # ask for a prerelease
kova add json@3.0.0 left@2.0.0             # change several at once
```

- With no version, a listed dependency moves to the newest release with the same major version, and `kova add` prints `json: 2.1.0 → 2.3.0`. It names a newer major version without taking it. A new dependency gets the newest release of all, or, when the build already uses the package, the newest on that major version.
- Several arguments are applied together, and if one is refused `kova.toml` stays as it was. Use this when packages have to move at the same time: with `json` and a `left` that uses it both listed, `json` 3.0.0 is refused until `left` asks for it too.
- The build may use a higher version than a line asks for, because another package asks for it: `json@1.3.0; the build uses 1.4.0, asked for by right 1.2.0`.
- A 0.x version may break its callers in any 0.y release. `kova add` warns when its change gives a package another 0.y, or 1.x, than it asks for: `json 0.4.1 is used where right 1.2.0 asks for 0.3.2; it may behave differently`. It warns too when a package that asks for a release gets a prerelease. Test what uses it.
- When code no longer compiles after such a move, the first error in each package that asked for the older version has a note: `left 1.0.0 asks for json 0.3.2, but the build uses 0.4.1 because right 1.2.0 asks for it`, and what to run. A local copy of another major version than a line asks for gets the note too. The error may still have another cause: the note can't tell.
- Offline, give a version whose files are already cached; finding the newest one needs the repository.
- Each `[deps]` line names the package as its own `kova.toml` does (`deps-name`). A Git dependency is fetched at the tag `v<version>`, whose `kova.toml` must give that version (`deps-version`).
- A Git line without a hash is `deps-hash`: run `kova add <dep>@<version>` to fill it in. A later mismatch reports both hashes; check what changed at the tag before accepting the new hash.
- The hash covers the files a build reads: `kova.toml`, `src/`, `c.h`, `js.js`, `js/` and the sources in every C table, even those for other targets. Editing the repository's README or docs doesn't change it. A symbolic link in the repository isn't part of the package, on any system: commit the file itself.
- No lockfile and no solver: each package in the graph states a minimum version, and the build uses the highest minimum asked for anywhere, one copy per package. Two URLs for one package don't build (`deps-source`).
- Two major versions of one package don't build either (`deps-major`): if `left` asks for `json` 1.5.0 and `right` for 2.0.0, the error shows who asks for each and how to bring them together. 0.x and 1.x count as one major version. To publish a breaking change that users can take step by step, add a public module for the new API (`json::v2` in `json` 1.9) or use a new package name.
- A package imports `std`, its own modules, and the root and `public` modules of packages it lists itself. Importing a dependency's dependency needs its own line (`not-a-dependency`); a non-`public` module is `private-module`.
- A dependency is a library: `fn main` in its root module is `dependency-main`. Its `cmd/` is neither read nor hashed. Its test files aren't read, its files aren't formatted, and its warnings aren't shown.
- git may use https and ssh only, unless the environment sets `GIT_ALLOW_PROTOCOL`.
- Fetched sources are cached in `$XDG_CACHE_HOME/kova/deps/` (else `~/.cache/kova/deps/`), shared by every checkout on the machine. If cached files change, the next build fetches them again and checks the fetched files against the manifest hash. The cache budget is in `kova doc cli#flags`.

To develop two packages side by side, run `kova add ../prices` instead of giving a Git URL. Give `kova add` an absolute path or a path from your working directory (`./json` for a child directory). It writes a path relative to the package's `kova.toml`:

See the `[deps]` line in [Packages](#packages).

The directory must contain a package (`kova.toml` and `src/`). The compiler reads the files on each build, with no copy in the dependency cache. Don't combine `path` with `git`, `version` or `hash`. Run `kova add prices` to see the current path. Give the Git URL to `kova add` before publishing to write a portable dependency line again.

A local package can list another local path, but a Git dependency can't. As with Git dependencies, only the library's public API is available to callers. If another package asks for the same name from Git, the whole build uses the local copy, whatever version was asked for, and prints a note on standard error.

## Prereleases

A prerelease is `X.Y.Z-alpha.N`, `X.Y.Z-beta.N` or `X.Y.Z-rc.N`, where `N` is a number with no leading zeros, `0` allowed. To publish one, give `version = "2.0.0-rc.1"` in `kova.toml` and tag that commit `v2.0.0-rc.1`. To use one, ask for it by name:

```text
kova add json@2.0.0-rc.1
```

- Order: `1.9.0`, `2.0.0-alpha.1`, `2.0.0-beta.1`, `2.0.0-rc.9`, `2.0.0-rc.10`, `2.0.0`. Any tool that follows Semantic Versioning sorts them the same way.
- No other label is a version, because it would sort wrong: Semantic Versioning puts `rc10` before `rc9`. The error gives the spelling to use: `rc.1` for `rc1` or `RC.1`, `beta.0` for `beta`. `+build` is refused too, since versions that differ only there have no order.
- A prerelease belongs to its major version: `json` 1.9.0 and 2.0.0-rc.1 don't build together (`deps-major`).
- With no version, `kova add` never takes a prerelease. It names one newer than the version it takes: `note: json 2.0.0-rc.1 is a newer prerelease: kova add json@2.0.0-rc.1`. If the repository has only prereleases, it refuses and gives the command for the newest.
- `kova add json` moves a line that asks for a prerelease to a release that is newer. Until there is one the line stays, and a newer prerelease is named.
- A release may depend on a prerelease. The build uses the version named, or a higher one that another package asks for.

## Local Git Dependencies

Use a path dependency for live edits. To exercise the same tag and hash checks as a published dependency, commit the library (including `kova.toml` and `src/`) to a local Git repository. For a library whose manifest version is `"0.1.0"`, run these commands from the consuming package, with `prices` next to it:

```sh
git -C ../prices tag v0.1.0
GIT_ALLOW_PROTOCOL=file kova add "file://$(realpath ../prices)@0.1.0"
```

The `file://` URL is absolute and machine-local; don't publish that entry. Allow the file protocol only for a repository you trust. When a build needs to fetch it again, set `GIT_ALLOW_PROTOCOL=file` for that command too.

`kova test ../prices` tests the library's working tree, not the tagged copy. To test the tag itself, check it out in a separate Git worktree and run `kova test` there.

## File Names

- Use `snake_case` for file and module names. Only files take dotted parts, as in `watch.linux.test.kova`.
- A [target word](platforms.md#what-a-package-is-for) selects the file for an OS or one exact target. Several words mean **any** of them. `backend_linux.kova` is an ordinary file for every target. An unknown or repeated word is an error (`file-name`).
- Exactly one declaration must apply at each use. `wait` in both `backend.linux.kova` and `backend.linux-arm64.kova` is a duplicate on `linux-arm64`.
- Put `pub` declarations of the root module and modules listed in `public` in files for every target. A shared `pub fn` can call a private function with a different implementation on each target. Other modules can use `pub` in selected files. A selected file may also declare `main`, tests and C or JavaScript exports.
- Types declared in selected files are owners: they move, with no derived `clone`, equality or hash.
