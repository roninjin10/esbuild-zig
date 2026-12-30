# Bundle JavaScript from Zig

Build a browser script, SDK or worker with a single call to esbuild.
This package replaces the JavaScript client for a one-entry build. The
official esbuild 0.28.2 executable still does the parsing, bundling and
minification. The client sends one binary request over stdin, so even a
generated constant larger than 128 KiB can reach the bundler.

## Build an example without Node

Start in an empty directory on Linux x86-64 with Zig 0.17.1, Git, Bash,
curl, tar, grep and GNU coreutils. You need access to GitHub and the npm
registry. The [installer](tests/install.sh) verifies both the archive and
the extracted executable using SHA-256. It requires no npm client.

```bash
git clone https://github.com/roninjin10/esbuild-zig.git
cd esbuild-zig
zig build
bash tests/install.sh
driver="$PWD/zig-out/bin/esbuild-json"
exe="$PWD/zig-out/bin/esbuild-0.28.2"
"$driver" --help
"$exe" --version
```

The commands print the usage line and `0.28.2`. Compile and run the
[Zig caller](examples/bundle.zig) from the same directory.

```bash
zig build-exe --dep esbuild -Mroot=examples/bundle.zig -Mesbuild=src/root.zig -femit-bin=zig-out/bin/example
./zig-out/bin/example "$exe" "$PWD"
```

Expect `(()=>{console.log(42);})();`. The caller imports
[answer.js](examples/answer.js) from in-memory source. For a file entry,
try a fresh project under /tmp.

```bash
trial=$(mktemp -d /tmp/esbuild-zig.XXXXXXXX)
printf '%s\n' 'console.log(40 + 2)' > "$trial/index.js"
printf '{"cwd":"%s","entry":"index.js","flags":["--bundle","--minify"]}\n' "$trial" > "$trial/request.json"
"$driver" "$exe" < "$trial/request.json"
```

Expect the same output. Change `index.js` to `console.log(43)` and repeat
the last command. The output now contains `console.log(43)`. To check
diagnostics and recover the edited file, run

```bash
mv "$trial/index.js" "$trial/saved.js"
if "$driver" "$exe" < "$trial/request.json" > "$trial/out" 2> "$trial/err"; then
  echo "Unexpected success"
else
  echo "Build exited with $?"
fi
test ! -s "$trial/out"
grep -F 'Could not resolve' "$trial/err"
mv "$trial/saved.js" "$trial/index.js"
"$driver" "$exe" < "$trial/request.json"
rm -rf -- "$trial"
```

The failed build exits with 1. The restored build prints the bundle for
43. Removing the checkout removes the local installation.

## Use the library

The module name is `esbuild`. The example above imports it directly.
For a package dependency, pin the commit you verified, then add the
module to your executable's build.

```zig
const client = b.dependency("esbuild", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("esbuild", client.module("esbuild"));
```

Call `esbuild.build(allocator, io, executable, request)` with an absolute
executable path. The returned result owns its slices. Use
`defer result.deinit();` even when the build reports errors. A successful build
has one `output` byte slice, which can be empty. A rejected build has
null output and one or more `errors`. The `warnings` and `errors` arrays
hold raw message bytes in service order. Location details and notes are
omitted. Transport and malformed response errors use Zig's error union.

## Command input

Send one UTF-8 JSON object. For example, this reads source from the
request and resolves relative imports from /tmp.

```json
{"cwd":"/tmp","stdin":"console.log(42)","resolveDir":"/tmp","flags":["--bundle","--minify"]}
```

- Supply an absolute `cwd` and exactly one of `entry` or `stdin`. A file
  entry may be absolute or relative to `cwd`. Empty stdin is valid.
  Supply an absolute `resolveDir` only with stdin. Optional `nodePaths`
  lists absolute directories in resolution order.
- The [flag list](src/root.zig) accepts bundling, minification, format,
  platform, target, charset, global name, externals, defines, JS banners,
  extension loaders, TypeScript stdin with `--loader=ts`, JSX, inline
  source maps and inline, end-of-file or omitted
  legal comments. Use an array of strings without shell quoting.
- The command writes bundle bytes to stdout and diagnostics to stderr.
  Status 0 means success, 1 means a build error, and 2 means an invalid
  request, unsupported result or transport error.

## Limits

Use trusted projects and the verified executable. The child inherits the
environment, reads project files and can follow filesystem links. This
client provides no sandbox. Each call starts a new service and requires
the 0.28.2 handshake. The wire protocol is private to that release.

Only a single in-memory output is supported. Keep the JavaScript API for
plugins, multiple entries or assets, context rebuilds, watch mode, full
diagnostic objects or output management. The service cannot write the
bundle to disk. The caller chooses whether to save it.

The JSON input and encoded request each have a 16 MiB cap. The response
limit is 32 MiB including framing. At most 4,096 flags and 65,536 messages
per diagnostic array are accepted. A 60-second deadline covers reading
the response. Use an external job timeout to bound process startup,
the stdin write and waiting for the process to exit.

## Verify your checkout

The unit suite includes a temporary service that checks the entire request
and sends back a reply larger than a pipe buffer. It also sends truncated
and oversized output, reports errors and returns an incompatible version.
These tests run offline on Linux and use `/bin/sh`, `/bin/chmod`, `dirname`,
`cmp`, `cat` and GNU `head`. The temporary directory must allow execution.

After the setup above, run

```bash
zig fmt --check build.zig build.zig.zon src tests examples
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
bash tests/cli.sh
```

The optional reference comparison requires Node 26.15.1 and npm.

```bash
bash tests/compare.sh
```

Expect `count=74 rejected=12`. The comparison checks all successful bundle
bytes, warnings, the first error message on rejection, process status and empty
stdout on failures. It includes a define larger than 128 KiB. The npm
installation and fixtures live in temporary directories and are removed
on exit.

Released under the [MIT license](LICENSE). The separately downloaded
[esbuild executable](https://github.com/evanw/esbuild/tree/v0.28.2)
has its own license.
