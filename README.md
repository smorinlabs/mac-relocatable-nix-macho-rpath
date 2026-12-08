# mac-relocatable-nix-macho-rpath

Native Mach-O `@loader_path` and `@rpath` relocation experiment for Nix closures on macOS (Apple Silicon `arm64`).

Part of the [`smorinlabs/mac-relocatable-nix`](https://github.com/smorinlabs/mac-relocatable-nix) experiment series.

## Inspiration

This experiment is the macOS counterpart to Farid Zakaria's (`fzakaria`) Linux `$ORIGIN` `RUNPATH` work:

- [`NixOS/nixpkgs#534339`](https://github.com/NixOS/nixpkgs/pull/534339) — *auto-patchelf & patchelf: add options to generate relative RPATHs (`$ORIGIN`)*
- [*Nix needs relocatable binaries*](https://fzakaria.com/2026/06/21/nix-needs-relocatable-binaries) (Jun 21, 2026)
- [*One store, two frontends*](https://fzakaria.com/2026/10/17/one-store-two-frontends) (Oct 17, 2026)

On Linux ELF, rewriting `RUNPATH` to `$ORIGIN/../../<hash>-pkg/lib` only solves half the binary problem because `PT_INTERP` still hardcodes `/nix/store/.../ld-linux.so` (which motivated Farid's Linux 7.3 BPF `binfmt_misc` work).

**Key macOS difference:** Mach-O executables do **not** have a Nix-managed `PT_INTERP`; every binary uses the fixed system dynamic linker `/usr/lib/dyld`. Meanwhile, `dyld` already supports `$ORIGIN`-style relative tokens natively: `@loader_path` (directory of the image containing the load command) and `@rpath` paired with `LC_RPATH`.

## Approach

`scripts/relocate_macho.py` walks a copied Nix store root (`<root>/nix/store/<hash>-<name>/...`), finds every Mach-O executable and `.dylib`, and rewrites store-prefixed `LC_ID_DYLIB`, `LC_LOAD_DYLIB`, and `LC_RPATH` entries via `install_name_tool` in two modes:

1. **Direct `@loader_path` (`--mode loader_path`):** rewrites `LC_LOAD_DYLIB` directly to `@loader_path/../../<hash>-<dep>/lib/libfoo.dylib`.
2. **`@rpath` + `LC_RPATH` (`--mode rpath`):** rewrites `LC_LOAD_DYLIB` to `@rpath/libfoo.dylib` and adds `LC_RPATH=@loader_path/../../<hash>-<dep>/lib`.

Both modes keep every 32-character Nix store hash intact in the binary headers so Nix's hash-based reference scanner continues to work.

To guarantee relocated real `/nix/store` binaries are not silently loading libraries from the host `/nix/store`, the real-Nix test runs under macOS `sandbox-exec` with `(deny file-read* (subpath "/nix/store"))(deny process-exec* (subpath "/nix/store"))` and inspects `DYLD_PRINT_LIBRARIES=1`.

## Running the Experiment

```bash
./run_all.sh
```

Or run each harness individually:

```bash
./synthetic/run_synthetic.sh   # Requires only Xcode Command Line Tools (no Nix needed)
./real-nix/run_real_nix.sh     # Copies jq and bash closures from local /nix/store
```

## Observed Results

Measured on **macOS 27.2.1** (`Darwin 27.2.0`, Apple Silicon `arm64`, `Nix 2.31.6`):

| Test Case | Outcome | Observed Detail |
|---|---|---|
| Synthetic unpatched binary after deleting original store | **FAIL** (`exit=134`) | `dyld` aborts: `Library not loaded: /tmp/.../orig/nix/store/.../libgreet.dylib` |
| Synthetic `@loader_path` without explicit `codesign` | **PASS** (`exit=0`) | Modern Apple `install_name_tool` automatically regenerated an ad-hoc signature (`flags=0x20002(adhoc,linker-signed)`). |
| Synthetic binary after `codesign --remove-signature` | **FAIL** (`exit=137`) | Kernel killed unsigned `arm64` binary immediately (`Killed: 9`), confirming non-`install_name_tool` Mach-O editors must re-sign. |
| Synthetic `@loader_path` + `codesign` | **PASS** (`exit=0`) | Loaded `libgreet.dylib` exclusively from relocated store; 32-char hash preserved in `otool -L`. |
| Synthetic `@rpath` + `LC_RPATH=@loader_path/...` | **PASS** (`exit=0`) | Resolved `@rpath/libgreet.dylib` via `LC_RPATH` from relocated store. |
| Synthetic baked data path (`BAKED_DATA_PATH`) | **STILL BROKEN** | `baked_data_exists: no` — Mach-O header rewriting does not fix hardcoded data strings. |
| Synthetic `#!` scripts (absolute and `#!@loader_path/...`) | **FAIL** (`exit=126`) | XNU reports `bad interpreter: No such file or directory`. |
| Real `/nix/store` `jq` unpatched under `sandbox-exec` blocking `/nix/store` | **FAIL** (`exit=134`) | `dyld` blocked from reading `/nix/store/.../libjq.1.dylib`. |
| Real `/nix/store` `jq` + `bash` closures (44 Mach-O files rewritten) under `sandbox-exec` | **PASS** (`exit=0`) | Both `jq` (`libjq`, `libonig`) and `bash` (`libreadline`, `libhistory`, `libncursesw`, `libiconv`, `libcharset`) ran cleanly with **`real_nix_store_loads=0`** in `DYLD_PRINT_LIBRARIES=1`. |
| Real `/nix/store` `#!` bash script under `sandbox-exec` | **FAIL** (`exit=71`) | `sandbox-exec` blocked XNU from executing `/nix/store/.../bin/bash` (`Operation not permitted`). |

## Takeaways

- **Pure Mach-O binaries are far easier to make relocatable on macOS than ELF binaries on Linux** because there is no Nix-owned `PT_INTERP` to relocate—`@loader_path` (or `@rpath` + `LC_RPATH`) is sufficient for arbitrarily deep transitive `.dylib` closures (44 Mach-O binaries/plugins relocated in one pass).
- **What remains unsolved by this approach alone:** `#!` scripts (see [`mac-relocatable-nix-launcher`](https://github.com/smorinlabs/mac-relocatable-nix-launcher) and [`mac-relocatable-nix-xnu-probes`](https://github.com/smorinlabs/mac-relocatable-nix-xnu-probes)) and hardcoded `/nix/store` strings in data/config files or shell wrappers.
