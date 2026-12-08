# mac-relocatable-nix-macho-rpath

**Outcome:** Rewriting Mach-O dynamic library paths to `@loader_path` makes real Nix binaries on Apple Silicon macOS relocatable with zero kernel changes, zero root privileges, and zero reads from `/nix/store`. Across a real `jq` and `bash` closure copied out of `/nix/store`, all 44 Mach-O executables and shared libraries ran cleanly under a kernel sandbox blocking `/nix/store`. However, this approach does not relocate `#!` script interpreters or hardcoded `/nix/store` data strings inside binaries.

This repository is Experiment 1 of five in the [`smorinlabs/mac-relocatable-nix`](https://github.com/smorinlabs/mac-relocatable-nix) series, which tests whether Linux relocatable-Nix strategies work on macOS.

## Inspiration and Context

Nix guarantees reproducible builds by embedding absolute `/nix/store/<hash>-<name>` paths inside executables, shared libraries, scripts, and data files. Moving a store closure to another directory breaks those paths, and changing the store prefix at evaluation time alters every derivation hash so prebuilt binaries from `cache.nixos.org` can no longer be substituted.

This experiment is the macOS counterpart to Farid Zakaria's Linux `$ORIGIN` `RUNPATH` work:

- [`NixOS/nixpkgs#534339`](https://github.com/NixOS/nixpkgs/pull/534339), the Nixpkgs pull request adding relative `$ORIGIN` `RUNPATH` generation to `patchelf` and `autoPatchelfHook`.
- [*Nix needs relocatable binaries*](https://fzakaria.com/2026/06/21/nix-needs-relocatable-binaries) (June 21, 2026), the problem statement explaining why absolute store paths block rootless Nix and remote build executors.
- [*One store, two frontends*](https://fzakaria.com/2026/10/17/one-store-two-frontends) (October 17, 2026), which demonstrates using relocatable Nix closures as Buck2 tree artifacts on remote workers.

On Linux ELF binaries, rewriting `DT_RUNPATH` (the shared library search path) to use `$ORIGIN` (the dynamic linker token for the executable directory) only solves half the problem. Linux binaries still embed an absolute `/nix/store/.../ld-linux.so` path inside `PT_INTERP` (the ELF program interpreter header), which required Farid Zakaria and Christian Brauner to add BPF-backed `binfmt_misc` support in Linux 7.3.

On macOS, Mach-O binaries have an architectural advantage. Every macOS executable uses the fixed operating-system dynamic linker `/usr/lib/dyld` instead of a Nix-managed loader inside `/nix/store`. Meanwhile, `dyld` (the macOS dynamic linker) natively supports `@loader_path` (the token that resolves to the directory containing the loading binary or `.dylib`) and `@rpath` (the token resolved against `LC_RPATH` search paths).

## How the Experiment Works

The Python script `scripts/relocate_macho.py` walks a copied store root directory (`<root>/nix/store/<hash>-<name>/...`), identifies every Mach-O executable and `.dylib` shared library by its magic bytes, and inspects existing paths with `otool` (the macOS Mach-O inspection tool). It then calls `install_name_tool` (the macOS tool that edits Mach-O library paths) in one of two modes, followed by ad-hoc re-signing with `codesign` (the macOS code-signing tool):

1. **Direct `@loader_path` mode (`--mode loader_path`):** Rewrites `LC_ID_DYLIB` (a library's own install name) to `@loader_path/<filename>` and rewrites every store-prefixed `LC_LOAD_DYLIB` (linked dependency path) to a relative `@loader_path/../../<hash>-<dep>/lib/<libname>` path.
2. **Search-path `@rpath` mode (`--mode rpath`):** Rewrites `LC_LOAD_DYLIB` to `@rpath/<libname>` and appends an `LC_RPATH` (runtime search directory) entry set to `@loader_path/../../<hash>-<dep>/lib`.

The before-and-after `otool -L` output below shows how `scripts/relocate_macho.py` transforms the real Nix `jq` executable in direct `@loader_path` mode.

```text
before:
  /nix/store/an0a5rm99xsaj4pqfnlwsnc288rb4chm-jq-1.8.1/lib/libjq.1.dylib
  /nix/store/nymckzfkln910fpms758iwwanqp2ylsn-oniguruma-6.9.10-lib/lib/libonig.5.dylib

after:
  @loader_path/../../an0a5rm99xsaj4pqfnlwsnc288rb4chm-jq-1.8.1/lib/libjq.1.dylib
  @loader_path/../../nymckzfkln910fpms758iwwanqp2ylsn-oniguruma-6.9.10-lib/lib/libonig.5.dylib
```

Reading: every 32-character Nix store hash remains verbatim inside the Mach-O header, so Nix's hash-based reference scanner continues to track dependencies even though the leading `/nix/store` prefix is gone.

## Prerequisites and Verification

The experiment includes two test harnesses:

- **Synthetic store fixture (`synthetic/run_synthetic.sh`):** Requires only macOS Xcode Command Line Tools (`clang`, `otool`, `install_name_tool`, `codesign`, and `python3`). It builds a mock C executable, shared `.dylib`, and `#!` script in a temporary store tree, copies them to relocated directories, and deletes the original store tree before running.
- **Real Nix closure fixture (`real-nix/run_real_nix.sh`):** Additionally requires Nix and existing `jq` and `bash-interactive` packages in `/nix/store`. To prove relocated binaries never fall back to the host `/nix/store`, the script runs every check inside `sandbox-exec` (the macOS Seatbelt sandbox CLI) with a profile denying both `file-read*` and `process-exec*` on `/nix/store`, and inspects `DYLD_PRINT_LIBRARIES=1` (the `dyld` environment variable that logs every loaded image path).

Run both harnesses with one command, or run either harness on its own:

```bash
./run_all.sh
./synthetic/run_synthetic.sh
./real-nix/run_real_nix.sh
```

How success is observed: the command exits with status `0`, the unpatched baselines abort with `exit=134` (`Library not loaded`), the relocated `jq` and `bash` executables print their expected output, and `DYLD_PRINT_LIBRARIES=1` reports `real_nix_store_loads=0`.

## Observed Results

All measurements below were observed on **macOS 27.2.1** (`Darwin 27.2.0`, Apple Silicon `arm64`, System Integrity Protection enabled, `Nix 2.31.6`). The table answers which parts of a Nix closure become relocatable when only Mach-O load commands are rewritten.

| Test case | Expected | Observed outcome | Key evidence |
|---|---|---|---|
| Synthetic unpatched binary after deleting original store | Fail | Fail (`exit=134`) | `dyld` aborted with `Library not loaded: /tmp/.../orig/nix/store/.../libgreet.dylib`. |
| Synthetic `@loader_path` without explicit `codesign` | Fail if unsigned | Pass (`exit=0`) | Apple's `install_name_tool` on macOS 27.2.1 automatically regenerated an ad-hoc signature (`flags=0x20002(adhoc,linker-signed)`). |
| Synthetic binary after `codesign --remove-signature` | Fail | Fail (`exit=137`) | The kernel killed the unsigned `arm64` binary with `SIGKILL` (`Killed: 9`), proving that custom Mach-O editors other than `install_name_tool` must re-sign binaries. |
| Synthetic `@loader_path` with `codesign` | Pass | Pass (`exit=0`) | Loaded `libgreet.dylib` only from the relocated tree and preserved the 32-character hash in `otool -L`. |
| Synthetic `@rpath` with `LC_RPATH=@loader_path/...` | Pass | Pass (`exit=0`) | Resolved `@rpath/libgreet.dylib` from the relocated tree via `LC_RPATH`. |
| Synthetic baked data path (`BAKED_DATA_PATH`) | Fail | Still broken | Printed `baked_data_exists: no` because Mach-O load-command edits do not rewrite string literals inside binary data sections. |
| Synthetic `#!` scripts (absolute and `#!@loader_path/...`) | Fail | Fail (`exit=126`) | XNU (the macOS kernel) rejected both with `bad interpreter: No such file or directory`. |
| Real `/nix/store` unpatched `jq` under `sandbox-exec` blocking `/nix/store` | Fail | Fail (`exit=134`) | `dyld` failed when Seatbelt blocked reads of `/nix/store/.../libjq.1.dylib`. |
| Real `/nix/store` `jq` and `bash` closures under `sandbox-exec` (all 44 store-prefixed Mach-O files rewritten) | Pass | Pass (`exit=0`) | Both `jq` (`libjq`, `libonig`) and `bash` (`libreadline`, `libhistory`, `libncursesw`, `libiconv`, `libcharset`, and 28 `libiconv/lib/i18n` plugins) ran with `real_nix_store_loads=0`. |
| Real `/nix/store` `#!` bash script under `sandbox-exec` | Fail | Fail (`exit=71`) | Seatbelt blocked XNU from executing `/nix/store/.../bin/bash` with `Operation not permitted`. |

Reading: `@loader_path` and `@rpath` completely solve dynamic linking for Mach-O executables and transitive `.dylib` closures on Apple Silicon macOS, while `#!` scripts and embedded data paths remain broken.

## Limits and What Was Not Tested

- **Scope of real-Nix testing:** Only the `jq-1.8.1-bin` and `bash-interactive-5.3p3` closures (44 Mach-O files total) were tested. Larger toolchains such as Python, LLVM, or Rust were not tested here and may contain additional hardcoded `/nix/store` strings or `dlopen` calls.
- **Signing constraints:** Rewriting Mach-O headers invalidates Developer ID or notarized signatures if present on third-party binaries; ad-hoc re-signing is sufficient for Nix-built binaries but not for apps requiring Apple-signed entitlements.
- **Architecture:** Measurements were taken only on Apple Silicon (`arm64`), not Intel (`x86_64`).

## Relationship to the Rest of the Series

This approach is the cleanest foundation for compiled binaries on macOS because it requires no wrapper executables, no environment variables, no flat symlink farm, and no kernel modifications. To handle the remaining `#!` script gap on stock macOS, pair this approach with the scripts-only launcher in [`smorinlabs/mac-relocatable-nix-launcher`](https://github.com/smorinlabs/mac-relocatable-nix-launcher) or the `#!/bin/sh` trampoline in [`smorinlabs/mac-relocatable-nix-xnu-probes`](https://github.com/smorinlabs/mac-relocatable-nix-xnu-probes).
