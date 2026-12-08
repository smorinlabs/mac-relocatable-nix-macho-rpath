#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/exp1-synthetic.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

ORIG_STORE="$WORK/orig/nix/store"
LIB_HASH="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-libgreet-1.0"
APP_HASH="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-app-1.0"
SCR_HASH="cccccccccccccccccccccccccccccccc-script-1.0"

mkdir -p "$ORIG_STORE/$LIB_HASH/lib" "$ORIG_STORE/$APP_HASH/bin" "$ORIG_STORE/$APP_HASH/share" "$ORIG_STORE/$SCR_HASH/bin"
echo "config=ok" > "$ORIG_STORE/$APP_HASH/share/app.conf"

# 1. Build dylib with absolute Nix-style install_name
clang -dynamiclib \
  -install_name "$ORIG_STORE/$LIB_HASH/lib/libgreet.dylib" \
  -o "$ORIG_STORE/$LIB_HASH/lib/libgreet.dylib" \
  "$ROOT/synthetic/libgreet.c"

# 2. Build executable linked against absolute store path + baked data path
clang \
  -DBAKED_DATA_PATH="\"$ORIG_STORE/$APP_HASH/share/app.conf\"" \
  -o "$ORIG_STORE/$APP_HASH/bin/app" \
  "$ROOT/synthetic/app.c" \
  "$ORIG_STORE/$LIB_HASH/lib/libgreet.dylib"

# 3. Create a shebang script pointing to /bin/sh and invoking absolute app
cat > "$ORIG_STORE/$SCR_HASH/bin/run-app" <<EOF
#!$ORIG_STORE/$APP_HASH/bin/app
EOF
chmod +x "$ORIG_STORE/$SCR_HASH/bin/run-app"

# Also a script with a @loader_path / $ORIGIN shebang to test XNU support
cat > "$ORIG_STORE/$SCR_HASH/bin/run-origin-shebang" <<'EOF'
#!@loader_path/../../bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-app-1.0/bin/app
EOF
chmod +x "$ORIG_STORE/$SCR_HASH/bin/run-origin-shebang"

echo "=== [Synthetic 1] Baseline at original store ==="
otool -L "$ORIG_STORE/$APP_HASH/bin/app"
"$ORIG_STORE/$APP_HASH/bin/app"

# Copy store into three relocated trees and DELETE the original store
for variant in unsigned loader_path rpath; do
  mkdir -p "$WORK/reloc-$variant/nix"
  cp -R "$ORIG_STORE" "$WORK/reloc-$variant/nix/store"
done
rm -rf "$WORK/orig"

echo ""
echo "=== [Synthetic 2] Unpatched binary after deleting original store (expect FAIL) ==="
set +e
"$WORK/reloc-unsigned/nix/store/$APP_HASH/bin/app" 2>&1
echo "exit=$?"
set -e

echo ""
echo "=== [Synthetic 3] Rewritten with @loader_path without explicit codesign (check install_name_tool auto-resign vs stripped signature) ==="
python3 "$ROOT/scripts/relocate_macho.py" "$WORK/reloc-unsigned/nix/store" --orig-prefix "$ORIG_STORE" --mode loader_path --no-resign
codesign -dv "$WORK/reloc-unsigned/nix/store/$APP_HASH/bin/app" 2>&1 | grep -E 'Signature=|CodeDirectory' || true
"$WORK/reloc-unsigned/nix/store/$APP_HASH/bin/app"
echo "--- Now strip ad-hoc signature completely with codesign --remove-signature (expect SIGKILL 137 on arm64) ---"
codesign --remove-signature "$WORK/reloc-unsigned/nix/store/$APP_HASH/bin/app"
set +e
"$WORK/reloc-unsigned/nix/store/$APP_HASH/bin/app" 2>&1
echo "stripped_sig_exit=$?"
set -e

echo ""
echo "=== [Synthetic 4] Rewritten with @loader_path + ad-hoc codesign (expect PASS) ==="
python3 "$ROOT/scripts/relocate_macho.py" "$WORK/reloc-loader_path/nix/store" --orig-prefix "$ORIG_STORE" --mode loader_path
otool -L "$WORK/reloc-loader_path/nix/store/$APP_HASH/bin/app"
"$WORK/reloc-loader_path/nix/store/$APP_HASH/bin/app"
echo "hash_preserved_check: $(otool -L "$WORK/reloc-loader_path/nix/store/$APP_HASH/bin/app" | grep -c "$LIB_HASH") match(es)"

echo ""
echo "=== [Synthetic 5] Rewritten with @rpath + LC_RPATH=@loader_path/... + ad-hoc codesign (expect PASS) ==="
python3 "$ROOT/scripts/relocate_macho.py" "$WORK/reloc-rpath/nix/store" --orig-prefix "$ORIG_STORE" --mode rpath
otool -L "$WORK/reloc-rpath/nix/store/$APP_HASH/bin/app"
otool -l "$WORK/reloc-rpath/nix/store/$APP_HASH/bin/app" | grep -A2 LC_RPATH
"$WORK/reloc-rpath/nix/store/$APP_HASH/bin/app"

echo ""
echo "=== [Synthetic 6] Shebang scripts after relocation (expect FAIL: XNU has no @loader_path/\$ORIGIN in #!) ==="
set +e
"$WORK/reloc-loader_path/nix/store/$SCR_HASH/bin/run-app" 2>&1
echo "abs_shebang_exit=$?"
"$WORK/reloc-loader_path/nix/store/$SCR_HASH/bin/run-origin-shebang" 2>&1
echo "origin_shebang_exit=$?"
set -e
