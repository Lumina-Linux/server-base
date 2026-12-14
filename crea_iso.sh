#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

sudo rm -rf "$SCRIPT_DIR/work"
sudo rm -f "$SCRIPT_DIR/out/"*
sudo mkarchiso -v -w "$SCRIPT_DIR/work" -o "$SCRIPT_DIR/out" "$SCRIPT_DIR/lumina/"
