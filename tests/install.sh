#!/usr/bin/env bash
# Download the native executable only. No npm installation or lifecycle scripts.
set -euo pipefail
cd "$(dirname "$0")/.."
test "$(uname -sm)" = "Linux x86_64" || { echo 'Requires Linux x86-64' >&2; exit 1; }
mkdir -p zig-out/bin
tmp=$(mktemp -d zig-out/bin/.esbuild.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
curl -fsSL --retry 3 https://registry.npmjs.org/@esbuild/linux-x64/-/linux-x64-0.28.2.tgz -o "$tmp/esbuild.tgz"
echo "9573bb2233aab0f9ea7647d5cca9726113cc1768de61d66b17267f4db84488f6  $tmp/esbuild.tgz" | sha256sum -c -
tar -xOzf "$tmp/esbuild.tgz" package/bin/esbuild >"$tmp/esbuild"
echo "e1698a3d5c6c0798fee4fd3b5cc816651f460c63d390a7a26ea4beb0b1884100  $tmp/esbuild" | sha256sum -c -
chmod 755 "$tmp/esbuild"
test "$("$tmp/esbuild" --version)" = 0.28.2
mv -fT "$tmp/esbuild" zig-out/bin/esbuild-0.28.2
echo "Installed esbuild 0.28.2 in $PWD/zig-out/bin"
