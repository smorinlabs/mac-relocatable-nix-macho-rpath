#!/usr/bin/env python3
"""Rewrite Mach-O LC_LOAD_DYLIB / LC_ID_DYLIB / LC_RPATH store paths to @loader_path."""

import argparse
import os
import stat
import subprocess
import sys
from pathlib import Path

MACHO_MAGICS = {
    b"\xfe\xed\xfa\xce",
    b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf",
    b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe",
    b"\xbe\xba\xfe\xca",
}


def is_macho(path: Path) -> bool:
    if path.is_symlink() or not path.is_file():
        return False
    try:
        with path.open("rb") as f:
            magic = f.read(4)
        return magic in MACHO_MAGICS
    except OSError:
        return False


def run(cmd: list[str], check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, text=True, capture_output=True, check=check)


def get_linked_dylibs(path: Path) -> tuple[str | None, list[str]]:
    id_proc = run(["otool", "-D", str(path)])
    id_lines = [l.strip() for l in id_proc.stdout.splitlines()[1:] if l.strip()]
    install_id = id_lines[0] if id_lines else None

    l_proc = run(["otool", "-L", str(path)])
    deps: list[str] = []
    for line in l_proc.stdout.splitlines()[1:]:
        dep = line.strip().split(" (", 1)[0]
        if dep and dep != install_id:
            deps.append(dep)
    return install_id, deps


def get_rpaths(path: Path) -> list[str]:
    proc = run(["otool", "-l", str(path)])
    rpaths: list[str] = []
    lines = proc.stdout.splitlines()
    for i, line in enumerate(lines):
        if "cmd LC_RPATH" in line:
            for j in range(i + 1, min(i + 6, len(lines))):
                s = lines[j].strip()
                if s.startswith("path "):
                    rpaths.append(s.split("path ", 1)[1].split(" (offset", 1)[0])
                    break
    return rpaths


def make_writable(path: Path) -> int:
    orig_mode = path.stat().st_mode
    if not (orig_mode & stat.S_IWUSR):
        path.chmod(orig_mode | stat.S_IWUSR)
    return orig_mode


def rewrite_macho(
    binary: Path,
    store_root: Path,
    orig_store_prefix: str,
    mode: str,
    resign: bool,
) -> dict:
    install_id, deps = get_linked_dylibs(binary)
    rpaths = get_rpaths(binary)
    prefix = orig_store_prefix.rstrip("/") + "/"
    rel_from_store = binary.relative_to(store_root)
    binary_dir_rel = rel_from_store.parent

    changes: list[str] = []
    added_rpaths: set[str] = set()
    existing_rpaths = set(rpaths)
    args: list[str] = []

    if install_id and install_id.startswith(prefix):
        if mode == "rpath":
            new_id = f"@rpath/{binary.name}"
        else:
            new_id = f"@loader_path/{binary.name}"
        args.extend(["-id", new_id])
        changes.append(f"id: {install_id} -> {new_id}")

    for dep in deps:
        if not dep.startswith(prefix):
            continue
        dep_rel = Path(dep[len(prefix) :])
        rel_path = os.path.relpath(dep_rel, binary_dir_rel)
        if mode == "rpath":
            dep_dir_rel = os.path.relpath(dep_rel.parent, binary_dir_rel)
            rpath_entry = "@loader_path" if dep_dir_rel == "." else f"@loader_path/{dep_dir_rel}"
            new_dep = f"@rpath/{dep_rel.name}"
            args.extend(["-change", dep, new_dep])
            changes.append(f"dep: {dep} -> {new_dep}")
            if rpath_entry not in existing_rpaths and rpath_entry not in added_rpaths:
                args.extend(["-add_rpath", rpath_entry])
                added_rpaths.add(rpath_entry)
                changes.append(f"rpath+: {rpath_entry}")
        else:
            new_dep = f"@loader_path/{rel_path}"
            args.extend(["-change", dep, new_dep])
            changes.append(f"dep: {dep} -> {new_dep}")

    for rp in rpaths:
        if rp.startswith(prefix):
            rp_rel = Path(rp[len(prefix) :])
            rel_rp = os.path.relpath(rp_rel, binary_dir_rel)
            new_rp = "@loader_path" if rel_rp == "." else f"@loader_path/{rel_rp}"
            args.extend(["-rpath", rp, new_rp])
            changes.append(f"rpath: {rp} -> {new_rp}")

    if not args:
        return {"file": str(rel_from_store), "changed": False, "changes": []}

    orig_mode = make_writable(binary)
    try:
        run(["install_name_tool", *args, str(binary)])
        if resign:
            run(["codesign", "--force", "--sign", "-", str(binary)])
    finally:
        binary.chmod(orig_mode)

    return {"file": str(rel_from_store), "changed": True, "changes": changes}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("store_root", type=Path, help="Path to relocated store directory (contains <hash>-<pkg> entries)")
    parser.add_argument("--orig-prefix", default="/nix/store", help="Original absolute store prefix to rewrite")
    parser.add_argument("--mode", choices=["loader_path", "rpath"], default="loader_path", help="Rewrite directly with @loader_path or via @rpath + LC_RPATH")
    parser.add_argument("--no-resign", action="store_true", help="Skip ad-hoc codesign after install_name_tool (to demonstrate Apple Silicon SIGKILL)")
    args = parser.parse_args()

    store_root = args.store_root.resolve()
    count = 0
    for root, _, files in os.walk(store_root):
        for fname in sorted(files):
            p = Path(root) / fname
            if is_macho(p):
                res = rewrite_macho(
                    p,
                    store_root=store_root,
                    orig_store_prefix=args.orig_prefix,
                    mode=args.mode,
                    resign=not args.no_resign,
                )
                if res["changed"]:
                    count += 1
                    print(f"[patched] {res['file']}")
                    for c in res["changes"]:
                        print(f"    {c}")
    print(f"Total Mach-O files rewritten: {count}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
