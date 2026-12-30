import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, isAbsolute, join } from "node:path";
import { build, stop, version } from "esbuild";

const ESBUILD_VERSION = "0.28.2";
const EXPECTED_COUNTS = { accepted: 62, rejected: 12 };
// Linux rejects any single argv string of this size or larger.
const ARG_LIMIT = 128 * 1024;

const [zigDriver, executable] = process.argv.slice(2);
for (const path of [zigDriver, executable]) {
  assert.ok(path && isAbsolute(path), "usage: node compare.mjs /abs/zig-driver /abs/esbuild");
}

const mainSource = `/*! @license fixture */
import { add } from "./math.js";
import data from "./data.json";
import { vendor } from "vendor-kit";
import { flavor } from "dual";

class Counter {
  #value = 0;
  increment() { return ++this.#value; }
}

export const total = add(data.left, data.right);
export default async function run(input) {
  const { id = "none", ...rest } = input ?? {};
  return { id, rest, vendor, flavor, total, count: new Counter().increment() };
}
`;

const fixtures = {
  "src/main.js": mainSource,
  "src/entrée with spaces 日本.js": mainSource,
  "src/math.js": "export const add = (left, right) => left + right;\n",
  "src/data.json": '{ "left": 20, "right": 22 }\n',
  "src/sdk.js": `import { Effect } from "effect";
import * as Schema from "effect/Schema";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
export const Id = Schema.String;
export const load = (dir) =>
  Effect.tryPromise(() => readFile(join(dir, "config.json"), "utf8"));
`,
  "src/worker.js": `import { parentPort } from "node:worker_threads";
parentPort?.postMessage(VALUE);
`,
  "src/view.jsx": `import message from "./message.note";
export const View = () => <p title="fixture">{message}</p>;
`,
  "src/message.note": 'Text with "quotes" and ünïcode\n',
  "src/warn-latin.js": Buffer.from("/* é */ if(x === NaN)y();", "latin1"),
  "src/error-latin.js": Buffer.from("/* é */ const x = ;", "latin1"),
  "src/broken.js": "export const value = {;\n",
  "src/broken.json": '{ "left": }\n',
  "vendor modules/vendor-kit/index.js": 'export const vendor = "primary";\n',
  "override modules/vendor-kit/index.js": 'export const vendor = "override";\n',
  "node_modules/dual/package.json": JSON.stringify({
    name: "dual",
    exports: { browser: "./browser.js", node: "./node.js", default: "./default.js" },
  }),
  "node_modules/dual/browser.js": 'export const flavor = "browser";\n',
  "node_modules/dual/node.js": 'export const flavor = "node";\n',
  "node_modules/dual/default.js": 'export const flavor = "default";\n',
};

const profiles = {
  "browser iife": { platform: "browser", format: "iife", target: "es2022", legalComments: "none" },
  "legacy iife": { platform: "browser", format: "iife", target: "es2017", legalComments: "eof" },
  "neutral esm": { platform: "neutral", format: "esm", target: "node24", legalComments: "inline" },
  "node cjs": { platform: "node", format: "cjs", target: "es2022" },
  "node esm": { platform: "node", format: "esm", target: "node24" },
};

function writeFixtures(cwd) {
  for (const [path, contents] of Object.entries(fixtures)) {
    const file = join(cwd, path);
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(file, contents);
  }
}

function matrixCases(cwd) {
  const nodePaths = [join(cwd, "vendor modules")];
  const inputs = {
    relative: { entry: "src/main.js" },
    "dot relative": { entry: "./src/main.js" },
    absolute: { entry: join(cwd, "src/main.js") },
    "spaces and unicode": { entry: "src/entrée with spaces 日本.js" },
    stdin: { stdin: mainSource, resolveDir: join(cwd, "src") },
  };

  return Object.entries(profiles).flatMap(([profile, options]) =>
    [false, true].flatMap((minify) =>
      Object.entries(inputs).map(([input, source]) => ({
        name: `${profile}, ${minify ? "minified" : "readable"}, ${input}`,
        ...source,
        nodePaths,
        options: { bundle: true, ...options, minify },
      })),
    ),
  );
}

function acceptedCases(cwd) {
  const resolveDir = join(cwd, "src");
  const vendor = join(cwd, "vendor modules");
  const override = join(cwd, "override modules");

  return [
    {
      name: "neutral Node 24 SDK with effect and node:* external",
      entry: "src/sdk.js",
      options: {
        bundle: true,
        platform: "neutral",
        format: "esm",
        target: "node24",
        external: ["effect", "node:*"],
      },
    },
    {
      name: "Latin-1 source in warning metadata",
      entry: "src/warn-latin.js",
      options: {},
      expectWarning: true,
    },
    {
      name: "TypeScript stdin with runtime imports",
      stdin: 'import { run } from "runtime"; const n: number = 42; run(n)',
      resolveDir,
      stdinLoader: "ts",
      options: { bundle: true, format: "esm", external: ["runtime"] },
    },
    {
      name: "nested global name",
      entry: "src/main.js",
      nodePaths: [vendor],
      options: { bundle: true, format: "iife", globalName: "Acme.sdk", target: "es2022" },
    },
    {
      name: "worker with a define larger than one argv string",
      entry: "src/worker.js",
      minBytes: ARG_LIMIT,
      options: {
        bundle: true,
        platform: "node",
        format: "cjs",
        target: "es2022",
        define: { VALUE: JSON.stringify("x".repeat(ARG_LIMIT + 1)) },
      },
    },
    {
      name: "empty stdin, iife",
      stdin: "",
      resolveDir,
      options: { bundle: true, format: "iife" },
    },
    {
      name: "empty stdin, esm",
      stdin: "",
      resolveDir,
      options: { bundle: true, format: "esm" },
    },
    {
      name: "nodePaths precedence",
      stdin: 'export { vendor } from "vendor-kit";',
      resolveDir,
      nodePaths: [override, vendor],
      options: { bundle: true, format: "esm" },
    },
    {
      name: "define and banner escaping",
      stdin: "console.log(LABEL);",
      resolveDir,
      options: {
        bundle: true,
        format: "esm",
        define: { LABEL: JSON.stringify('a=b "c" \\ ü') },
        banner: { js: "// first line\n/* second = line */" },
      },
    },
    {
      name: "inline source map",
      entry: "src/main.js",
      nodePaths: [vendor],
      options: { bundle: true, format: "esm", sourcemap: "inline" },
    },
    {
      name: "automatic JSX and custom loader",
      entry: "src/view.jsx",
      options: {
        bundle: true,
        format: "esm",
        jsx: "automatic",
        loader: { ".note": "text" },
        external: ["react"],
      },
    },
    {
      name: "unbundled UTF-8 stdin with control characters",
      stdin: 'export const text = "😀 \\\\ \u2028 \u0001";\r\n',
      resolveDir,
      options: { format: "esm", charset: "utf8" },
    },
  ];
}

function rejectedCases(cwd) {
  const resolveDir = join(cwd, "src");
  const options = { bundle: true, format: "esm" };
  const fromStdin = (name, stdin, overrides) => ({
    name,
    stdin,
    resolveDir,
    options: { ...options, ...overrides },
    rejects: true,
  });

  return [
    { name: "Latin-1 source in error metadata", entry: "src/error-latin.js", options, rejects: true },
    fromStdin("invalid format", "void 0", { format: "umd" }),
    fromStdin("invalid target", "void 0", { target: "bogus" }),
    fromStdin("missing relative import", 'import "./missing.js";'),
    fromStdin("missing package", 'import "absent-package";'),
    { name: "package without its nodePaths", entry: "src/main.js", options, rejects: true },
    { name: "missing entry", entry: "src/absent.js", options, rejects: true },
    fromStdin("syntax error in stdin", "const = 1;"),
    fromStdin("syntax error in a dependency", 'import "./broken.js";'),
    fromStdin("invalid JSON dependency", 'import data from "./broken.json"; console.log(data);'),
    fromStdin("invalid named export", 'import { nope } from "./math.js"; console.log(nope);'),
    fromStdin("top-level await in cjs", "await 0; export {};", { format: "cjs" }),
  ];
}

/** Converts the esbuild API options used here to their CLI spelling. */
function toFlags(options) {
  return Object.entries(options).flatMap(([key, value]) => {
    const flag = `--${key.replace(/[A-Z]/g, (letter) => `-${letter.toLowerCase()}`)}`;
    if (value === false) return [];
    if (value === true) return [flag];
    if (Array.isArray(value)) return value.map((item) => `${flag}:${item}`);
    if (typeof value === "object") {
      return Object.entries(value).map(([name, item]) => `${flag}:${name}=${item}`);
    }
    return [`${flag}=${value}`];
  });
}

async function runReference(cwd, { entry, stdin, stdinLoader, resolveDir, nodePaths = [], options }) {
  const input = entry === undefined
    ? { stdin: { contents: stdin, resolveDir, loader: stdinLoader } }
    : { entryPoints: [entry] };
  try {
    const { outputFiles, warnings } = await build({
      ...options,
      ...input,
      nodePaths,
      absWorkingDir: cwd,
      logLevel: "silent",
      write: false,
    });
    assert.equal(outputFiles.length, 1, "reference must produce one output");
    return { bytes: Buffer.from(outputFiles[0].contents), warnings: warnings.map((w) => w.text) };
  } catch (error) {
    if (!error.errors?.length) {
      if (/^Invalid (value|target) /.test(error.message)) return { errorText: error.message };
      throw error;
    }
    return { errorText: error.errors[0].text };
  }
}

function runDriver(cwd, { entry = null, stdin = null, stdinLoader, resolveDir = null, nodePaths = [], options }) {
  const flags = toFlags(options);
  if (stdinLoader) flags.push("--loader=" + stdinLoader);
  const request = { cwd, entry, stdin, resolveDir, flags, nodePaths };
  const result = spawnSync(zigDriver, [executable], {
    cwd,
    input: JSON.stringify(request),
    maxBuffer: 32 << 20,
    timeout: 30_000,
  });
  assert.ifError(result.error);
  return result;
}

function assertSameBytes(actual, expected) {
  if (actual.equals(expected)) return;
  const length = Math.min(actual.length, expected.length);
  let offset = 0;
  while (offset < length && actual[offset] === expected[offset]) offset++;
  const excerpt = (bytes) =>
    JSON.stringify(bytes.subarray(Math.max(0, offset - 20), offset + 40).toString());
  assert.fail(
    `bytes differ at offset ${offset} (actual ${actual.length}, expected ${expected.length})\n` +
      `  actual:   ${excerpt(actual)}\n  expected: ${excerpt(expected)}`,
  );
}

async function verify(cwd, testCase) {
  const expected = await runReference(cwd, testCase);
  assert.equal(
    expected.errorText !== undefined,
    testCase.rejects ?? false,
    `unexpected reference outcome: ${expected.errorText ?? "build succeeded"}`,
  );

  const { status, stdout, stderr } = runDriver(cwd, testCase);
  const diagnostics = stderr.toString();

  if (testCase.rejects) {
    assert.equal(status, 1, `expected status 1, got ${status}: ${diagnostics}`);
    assert.equal(stdout.length, 0, "a rejected build must not write stdout");
    assert.ok(
      diagnostics.includes(expected.errorText),
      `stderr must include ${JSON.stringify(expected.errorText)}, got ${JSON.stringify(diagnostics)}`,
    );
    return;
  }

  assert.equal(status, 0, `expected status 0, got ${status}: ${diagnostics}`);
  if (testCase.expectWarning) assert(expected.warnings.length > 0);
  assert.equal(diagnostics, expected.warnings.map((msg) => "warning: " + msg + "\n").join(""));
  assertSameBytes(stdout, expected.bytes);
  if (testCase.minBytes) {
    assert.ok(stdout.length > testCase.minBytes, `output must exceed ${testCase.minBytes} bytes`);
  }
}

const listFiles = (root) => readdirSync(root, { recursive: true }).sort();

const root = realpathSync(mkdtempSync(join(tmpdir(), "zig-esbuild-")));
try {
  assert.equal(version, ESBUILD_VERSION, "esbuild package version");
  assert.equal(
    execFileSync(executable, ["--version"], { encoding: "utf8" }).trim(),
    ESBUILD_VERSION,
    "esbuild executable version",
  );

  const cwd = join(root, "project with spaces ü");
  writeFixtures(cwd);
  const filesBefore = listFiles(root);

  const cases = [...matrixCases(cwd), ...acceptedCases(cwd), ...rejectedCases(cwd)];
  const rejected = cases.filter((testCase) => testCase.rejects).length;
  assert.deepEqual({ accepted: cases.length - rejected, rejected }, EXPECTED_COUNTS);

  let failed = 0;
  for (const testCase of cases) {
    try {
      await verify(cwd, testCase);
    } catch (error) {
      failed++;
      console.error(`FAIL ${testCase.name}\n${error.message}\n`);
    }
  }

  assert.deepEqual(listFiles(root), filesBefore, "builds must not create or remove files");
  if (failed > 0) {
    console.error(`failed=${failed}`);
    process.exitCode = 1;
  }
  console.log(`count=${cases.length} rejected=${rejected}`);
} finally {
  await stop();
  rmSync(root, { recursive: true, force: true });
}