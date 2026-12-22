<p align="center">
  <img src="docs/assets/logo.png" width="96" height="96" alt="zig-anything logo">
</p>

<h1 align="center">zig-anything</h1>

<p align="center">Port functions to Zig one at a time, verifying each against the original's recorded behavior.</p>

<p align="center">
<a href="https://github.com/Layfate/zig-anything/releases/latest"><img src="https://img.shields.io/github/v/release/Layfate/zig-anything?style=flat&colorA=111111&colorB=f7a41d&label=release" alt="Latest release"></a>
<a href="https://github.com/Layfate/zig-anything/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/Layfate/zig-anything/ci.yml?branch=main&style=flat&colorA=111111&label=CI" alt="CI status"></a>
<a href="https://ziglang.org/download/"><img src="https://img.shields.io/badge/zig-0.17.1-111111?style=flat&colorA=111111&colorB=f7a41d" alt="Zig 0.17.1"></a>
<a href="#license"><img src="https://img.shields.io/badge/license-MIT-111111?style=flat&colorA=111111&colorB=f7a41d" alt="MIT license"></a>
</p>

zig-anything is a command-line tool and MCP server for migrating performance-critical code to Zig incrementally. It records what the original function does, replays every recorded case against the Zig port, and switches callers only after all of them match. The application keeps working after every step.

It supports functions in twelve languages, and whole command-line programs in any language.

<p align="center">
  <img src="docs/assets/demo.gif" alt="A Python Levenshtein function and its Zig port running the same 253 recorded cases: 134.6 ms versus 6.5 ms" width="820">
</p>

## Contents

[How it works](#how-it-works) · [Installation](#installation) · [Quick start](#quick-start) · [Features](#features) · [Language support](#language-support) · [Performance](#performance) · [Requirements](#requirements) · [Limitations](#limitations) · [Documentation](#documentation) · [License](#license)

## How it works

1. **Record.** The original runs in its own runtime on generated edge cases and your own inputs. Every result is stored, including thrown errors.
2. **Port.** You or a coding agent write the Zig version of the function.
3. **Verify.** Every recorded case is replayed against the port. `gate` passes only when all of them match.
4. **Integrate.** Callers switch to the port through a native bridge and your tests run. If anything fails, the change is rolled back.

A mismatch is reported with its input, the expected result and the actual result:

```text
$ zig-anything diff fuzzyScore
case 22: different value
  args      ["🎉","emoji 🎉 ok"]
  expected  {"ok":0.75}
  got       {"ok":0.7}
285/288 cases match  [zig-port/fuzzyScore]
```

In this example, the port counted UTF-8 bytes where JavaScript counts UTF-16 code units.

## Installation

Install the npm package, which includes the binaries for every platform:

```sh
npm install -g https://github.com/Layfate/zig-anything/releases/download/v0.5.0/zig-anything-0.5.0.tgz
```

Python wheels and standalone binaries for Linux, macOS and Windows (x86_64 and arm64) are on the [releases page](https://github.com/Layfate/zig-anything/releases/latest). To build from source, see the [guide](docs/GUIDE.md#building-from-source).

To register the MCP server with Claude Code, Cursor and VS Code, run this from your project root:

```sh
zig-anything setup-agent
```

## Quick start

```sh
zig-anything plan src/                        # list what to port, in order
zig-anything init src/text.mjs slugify        # create the port unit zig-port/slugify
zig-anything record slugify                   # record the original's behavior
zig-anything coverage slugify                 # list lines no recorded case reaches
$EDITOR zig-port/slugify/src/port.zig         # write the port
zig-anything diff slugify                     # repeat until every case matches
zig-anything gate slugify --check-original --min-coverage 90
zig-anything bench slugify                    # time both versions on the same inputs
zig-anything integrate slugify -- npm test    # switch callers and run your tests
```

The [guide](docs/GUIDE.md#commands) documents every command and flag.

## Features

- **Semantic comparison.** `1`, `1.0` and `1e0` are equal, object key order is ignored, NaN and ±Infinity are preserved, and thrown errors are matched to Zig errors.
- **Native bridge.** Ports are callable from Node.js (Node-API, with a WebAssembly fallback) and Python (CPython extension, with a `ctypes` fallback). TypedArrays and NumPy arrays pass without copying.
- **Cross-compilation.** One machine builds the native modules for every supported platform.
- **Coverage reporting.** `coverage` lists the lines no recorded case executes, and `gate --min-coverage` enforces a threshold.
- **Automatic integration.** `integrate` rewires ES modules, CommonJS, TypeScript and Python, for sync and async functions.
- **MCP server.** `zig-anything mcp` lets a coding agent run the full workflow.

## Language support

| Language | Record, verify and benchmark | Coverage and fuzzing | Bridge and integrate |
| --- | :---: | :---: | :---: |
| JavaScript, TypeScript, Python | Yes | Yes | Yes |
| Ruby | Yes | Yes | No |
| Rust, C, Java, Kotlin, C#, Swift, PHP, PowerShell | Yes | No | No |

Where the bridge is not available, a finished port is plain Zig that you export with a C ABI and call yourself. See [Languages](docs/GUIDE.md#languages) for the details of each one.

## Performance

`bench` times both versions on the same recorded inputs and reports the result even when the port is slower.

| Function | Original | Time per call | One process, all cases |
| --- | --- | --- | --- |
| [`levenshtein`](examples/levenshtein-py) (253 cases) | Python 3.12 | 51.1 µs → 0.31 µs (164×) | 134.6 ms → 6.5 ms (20.7×) |
| [`fuzzyScore`](examples/fuzzy-js) (288 cases) | Node.js 24, V8 JIT | 61.3 ns → 32.5 ns (1.9×) | 43.6 ms → 6.9 ms (6.3×) |

<sub>Median of 5 runs on a Ryzen 7 5700X, Windows 11, Zig 0.17.1. <a href="docs/GUIDE.md#benchmarks">Methodology and commands to reproduce</a>.</sub>

Calls between languages add overhead. Through the Python extension, `levenshtein` is 115× faster rather than 164×, and a function as short as `fuzzyScore` is slower through the Node.js addon than the original. Port whole hot paths rather than very small functions.

## Requirements

| Task | Requirement |
| --- | --- |
| Building and verifying ports | Zig 0.17.1 ([version policy](docs/GUIDE.md#zig-version-compatibility)) |
| Recording JavaScript | Node.js 22.6+ |
| Recording TypeScript | Node.js 23.6+, or a configured loader |
| Recording Python | Python 3.8+ |
| Recording C | None beyond Zig (compiled with `zig cc`) |
| Recording other languages | The language's own [toolchain](docs/GUIDE.md#languages) |

## Limitations

- A passing gate means the port is equal on every recorded case, not proven equal. Use `coverage` and `fuzz` to find gaps, and add domain-specific inputs to `inputs.jsonl`.
- Functions must take and return values that can be represented as JSON.
- File, network and database effects are not compared.

The guide has the [full list](docs/GUIDE.md#scope-and-limitations).

## Documentation

- [Guide](docs/GUIDE.md): workflow, commands, configuration and benchmarks
- [Architecture](docs/ARCHITECTURE.md): how the tool is built
- [Changelog](CHANGELOG.md): changes in each release
- [Contributing](CONTRIBUTING.md): development setup and guidelines

## License

zig-anything is released under the [MIT License](LICENSE). Ports and generated code in your repository belong to you.
