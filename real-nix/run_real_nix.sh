#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/exp1-real-nix.XXXXXX)"
trap 'chmod -R u+w "$WORK" 2>/dev/null || true; rm -rf "$WORK"' EXIT

JQ_BIN="${JQ_BIN:-$(ls -d /nix/store/*-jq-*-bin | head -n 1)}"
BASH_PKG="${BASH_PKG:-$(for d in /nix/store/*-bash-interactive-*; do [[ -x "$d/bin/bash" ]] && { echo "$d"; break; }; done)}"

if [[ -z "$JQ_BIN" || -z "$BASH_PKG" ]]; then
  echo "ERROR: Could not find jq-*-bin and bash-interactive-* in /nix/store" >&2
  exit 1
fi

SANDBOX_PROFILE='(version 1)(allow default)(deny file-read* (subpath "/nix/store"))(deny process-exec* (subpath "/nix/store"))'

RELOC_STORE="$WORK/moved/nix/store"
mkdir -p "$RELOC_STORE"

echo "Copying real Nix closures for jq and bash..."
for p in $(nix-store -qR "$JQ_BIN" "$BASH_PKG"); do
  base="$(basename "$p")"
  if [[ ! -e "$RELOC_STORE/$base" ]]; then
    cp -R "$p" "$RELOC_STORE/$base"
  fi
done
chmod -R u+w "$RELOC_STORE"

JQ_BASE="$(basename "$JQ_BIN")"
BASH_BASE="$(basename "$BASH_PKG")"
JQ_RELOC="$RELOC_STORE/$JQ_BASE/bin/jq"
BASH_RELOC="$RELOC_STORE/$BASH_BASE/bin/bash"

# Create a Nix-style shebang script pointing into /nix/store/.../bin/bash
SCR_DIR="$RELOC_STORE/dddddddddddddddddddddddddddddddd-demo-script/bin"
mkdir -p "$SCR_DIR"
cat > "$SCR_DIR/demo.sh" <<EOF
#!$BASH_PKG/bin/bash
echo "hello from bash"
EOF
chmod +x "$SCR_DIR/demo.sh"

echo ""
echo "=== [Real Nix 1] Unpatched copied jq under sandbox blocking /nix/store (expect FAIL) ==="
set +e
echo '{"hello":"nix"}' | sandbox-exec -p "$SANDBOX_PROFILE" "$JQ_RELOC" -r .hello 2>&1
echo "unpatched_jq_exit=$?"
set -e

echo ""
echo "=== [Real Nix 2] Relocate closure with @loader_path + ad-hoc codesign ==="
python3 "$ROOT/scripts/relocate_macho.py" "$RELOC_STORE" --orig-prefix /nix/store --mode loader_path

echo ""
echo "=== [Real Nix 3] Relocated jq under sandbox blocking /nix/store (expect PASS) ==="
otool -L "$JQ_RELOC"
OUT=$(echo '{"hello":"relocated-jq"}' | sandbox-exec -p "$SANDBOX_PROFILE" env DYLD_PRINT_LIBRARIES=1 "$JQ_RELOC" -r .hello 2>"$WORK/dyld-jq.log")
echo "jq_output=$OUT"
echo "--- non-system dylibs loaded by jq ---"
grep -vE '/usr/lib/|/System/' "$WORK/dyld-jq.log"
NIX_HITS=$(grep -c ' /nix/store/' "$WORK/dyld-jq.log" || true)
echo "real_nix_store_loads=$NIX_HITS"
test "$OUT" = "relocated-jq"
test "$NIX_HITS" -eq 0

echo ""
echo "=== [Real Nix 4] Relocated bash under sandbox blocking /nix/store (expect PASS) ==="
OUT_BASH=$(sandbox-exec -p "$SANDBOX_PROFILE" env DYLD_PRINT_LIBRARIES=1 "$BASH_RELOC" -c 'echo "bash-$BASH_VERSION"' 2>"$WORK/dyld-bash.log")
echo "bash_output=$OUT_BASH"
echo "--- non-system dylibs loaded by bash ---"
grep -vE '/usr/lib/|/System/|move loaded to delayed:' "$WORK/dyld-bash.log"
NIX_HITS_BASH=$(grep -c ' /nix/store/' "$WORK/dyld-bash.log" || true)
echo "real_nix_store_loads=$NIX_HITS_BASH"
test "$NIX_HITS_BASH" -eq 0

echo ""
echo "=== [Real Nix 5] Nix-style #! script under sandbox blocking /nix/store (expect FAIL) ==="
set +e
sandbox-exec -p "$SANDBOX_PROFILE" "$SCR_DIR/demo.sh" 2>&1
echo "shebang_script_exit=$?"
set -e
