#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
driver="$PWD/zig-out/bin/esbuild-json"
exe="$PWD/zig-out/bin/esbuild-0.28.2"
zig build-exe --dep esbuild -Mroot=examples/bundle.zig -Mesbuild=src/root.zig -femit-bin="$tmp/example"
"$tmp/example" "$exe" "$PWD" >"$tmp/bundle"
grep -F 'console.log(42)' "$tmp/bundle"

# Keep stdout clean when diagnosis or transport fails. Check both status
# and message so a missing executable cannot pass a negative build test.
reject() {
    local status=0
    "$driver" "$2" <<<"$3" >"$tmp/out" 2>"$tmp/err" || status=$?
    if test "$status" -ne "$1" || test -s "$tmp/out" || ! grep -Fq "$4" "$tmp/err"; then
        echo "expected $1 ($4), got $status" >&2
        head -c 200 "$tmp/err" >&2
        exit 1
    fi
}
good='{"cwd":"/tmp","stdin":"console.log(42)","resolveDir":"/tmp","flags":["--bundle","--minify"]}'
reject 2 "$exe" '{}' MissingField
reject 2 "$exe" '{"cwd":"/tmp","stdin":"x"}' MissingResolveDir
reject 2 "$exe" '{"cwd":"/tmp","stdin":"","entry":"a.js"}' InvalidEntry
reject 2 "$exe" '{"cwd":"/tmp","entry":"index.js","flags":["--outfile=out.js"]}' UnsupportedFlag
reject 2 "$exe" '{"cwd":"/tmp","entry":"index.js","plugins":[]}' UnknownField
reject 2 esbuild "$good" InvalidExecutable
reject 2 /bin/false "$good" 'esbuild-json:'
reject 1 "$exe" '{"cwd":"/tmp","stdin":"const a = ;","resolveDir":"/tmp"}' Unexpected
reject 1 "$exe" '{"cwd":"/tmp","stdin":"import \"absent-package\"","resolveDir":"/tmp","flags":["--bundle"]}' 'Could not resolve'
"$driver" "$exe" <<<"$good" >"$tmp/out"
cmp "$tmp/bundle" "$tmp/out"
"$driver" "$exe" <<<'{"cwd":"/tmp","stdin":"let x = {a: 1, a: 2}","resolveDir":"/tmp"}' >"$tmp/out" 2>"$tmp/err"
grep -F 'warning: Duplicate key' "$tmp/err"
test -s "$tmp/out"
echo 'PASS library example, CLI input, build errors, warnings and recovery'
