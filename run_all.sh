#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
chmod +x "$ROOT/synthetic/run_synthetic.sh" "$ROOT/real-nix/run_real_nix.sh" "$ROOT/scripts/relocate_macho.py"

echo "========================================"
echo "EXPERIMENT 1: SYNTHETIC FIXTURE"
echo "========================================"
"$ROOT/synthetic/run_synthetic.sh"

echo ""
echo "========================================"
echo "EXPERIMENT 1: REAL /nix/store CLOSURES"
echo "========================================"
"$ROOT/real-nix/run_real_nix.sh"
