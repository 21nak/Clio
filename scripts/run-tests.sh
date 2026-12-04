#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> Building & running ClioTestRunner (CLT-safe, zero macro dependencies)..."
swift run ClioTestRunner
