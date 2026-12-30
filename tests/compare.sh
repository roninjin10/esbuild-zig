#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
driver="$PWD/zig-out/bin/esbuild-json"
exe="$PWD/zig-out/bin/esbuild-0.28.2"
test -x "$driver" && test -x "$exe" || { echo "Run zig build and bash tests/install.sh first" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cp tests/compare.mjs "$tmp/"
cd "$tmp"
echo '{"private":true}' >package.json
npm install --ignore-scripts --no-fund --no-audit esbuild@0.28.2
node compare.mjs "$driver" "$exe"
