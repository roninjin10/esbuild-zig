# Changelog

## 0.1.0

- Build one JavaScript entry from Zig with the esbuild 0.28.2 executable on Linux x86-64.
- Pass source, flags and module paths through the binary service protocol. A large define no longer needs to fit in a single command argument.
- Expose output bytes and ordered diagnostic text through the library and the `esbuild-json` command.
