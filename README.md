<p align="center">
  <img src="docs/assets/logo.png" width="120" height="120" alt="zig-anything logo">
</p>

<h1 align="center">zig-anything</h1>

<p align="center"><b>Port hot code to Zig one function at a time, and prove each port matches.</b><br>
JavaScript, TypeScript, Python, Rust, C, Java, Kotlin, C#, Swift, Ruby, PHP and PowerShell functions. CLI programs in any language.</p>

<p align="center">
<a href="https://github.com/Layfate/zig-anything/releases/latest"><img src="https://img.shields.io/github/v/release/Layfate/zig-anything?style=flat&colorA=111111&colorB=f7a41d&label=release" alt="Latest release"></a>
<a href="https://github.com/Layfate/zig-anything/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/Layfate/zig-anything/ci.yml?branch=main&style=flat&colorA=111111&label=CI" alt="CI status"></a>
<a href="https://ziglang.org/download/"><img src="https://img.shields.io/badge/zig-0.17.1-111111?style=flat&colorA=111111&colorB=f7a41d" alt="Zig 0.17.1"></a>
<a href="https://github.com/Layfate/zig-anything/stargazers"><img src="https://img.shields.io/github/stars/Layfate/zig-anything?style=flat&colorA=111111&colorB=f7a41d&label=stars" alt="GitHub stars"></a>
<a href="#license"><img src="https://img.shields.io/badge/license-MIT-111111?style=flat&colorA=111111&colorB=f7a41d" alt="MIT license"></a>
</p>

<p align="center">
  <img src="docs/assets/demo.gif" alt="A Python Levenshtein function and its Zig port running the same 253 recorded cases: 134.6 ms versus 6.5 ms" width="820">
</p>

<table align="center">
<tr>
<td align="center" width="25%"><h3>20.7×</h3>faster end to end<br><sub>Python levenshtein → Zig</sub></td>
<td align="center" width="25%"><h3>253 / 253</h3>recorded cases identical<br><sub>checked before callers switch</sub></td>
<td align="center" width="25%"><h3>~1 MB</h3>single static binary<br><sub>no runtime dependencies</sub></td>
<td align="center" width="25%"><h3>6</h3>platforms<br><sub>Linux, macOS, Windows · x64 and arm64</sub></td>
</tr>
</table>

## Why zig-anything

Rewrites fail in the gap between "it compiles" and "it does what the old code did". zig-anything closes that gap.

- **Record.** The original runs in its own runtime on generated edge cases, semantic traps and your inputs. Every result is stored, thrown errors included.
- **Port.** You or your coding agent write the Zig version of one function.
- **Verify.** Every recorded case is replayed against the port. `gate` passes only when all of them match.
- **Integrate.** Callers switch to the port through a native bridge, your tests run, and the change rolls back if anything fails.

Hottest function first, one at a time. The app works after every step.

```text
$ zig-anything diff fuzzyScore
case 22: different value
  args      ["🎉","emoji 🎉 ok"]
  expected  {"ok":0.75}
  got       {"ok":0.7}
285/288 cases match  [zig-port/fuzzyScore]
```

<sub>A real bug: the first port counted UTF-8 bytes; JavaScript counts UTF-16 code units. The recording caught it before any caller did.</sub>

## Install

```sh
npm i -g https://github.com/Layfate/zig-anything/releases/download/v0.4.0/zig-anything-0.4.0.tgz
zig-anything setup-agent   # registers the MCP server with Claude Code, Cursor and VS Code
```

Python wheels and standalone binaries for every platform are on the [releases page](https://github.com/Layfate/zig-anything/releases/latest).

Or hand it to your coding agent:

```text
Install zig-anything with npm i -g https://github.com/Layfate/zig-anything/releases/download/v0.4.0/zig-anything-0.4.0.tgz, then run zig-anything setup-agent. Run zig-anything plan, port each function in that order until zig-anything gate passes for it, then switch callers to it with zig-anything integrate.
```

## Usage

```sh
zig-anything plan src/                        # what to port, in what order
zig-anything init src/text.mjs slugify        # scaffold zig-port/slugify
zig-anything record slugify                   # record what the original does
zig-anything coverage slugify                 # lines no recorded case reaches
$EDITOR zig-port/slugify/src/port.zig         # write the port
zig-anything diff slugify                     # repeat until every case matches
zig-anything gate slugify --check-original --min-coverage 90
zig-anything bench slugify                    # time both sides on the same inputs
zig-anything integrate slugify -- npm test    # switch callers, verified
```

## Features

- **Semantic comparison.** `1`, `1.0` and `1e0` are equal, key order is ignored, NaN and ±Infinity survive, and thrown errors match Zig errors.
- **Native bridge.** Call ports from Node (Node-API, WebAssembly fallback) and Python (CPython extension, `ctypes` fallback). TypedArrays and numpy arrays pass without copying. One machine cross-compiles every platform.
- **Twelve source languages.** Compiled originals are built together with a recorder; a call that crashes the original is recorded as a crash and the rest still run. [What each language supports](docs/GUIDE.md#languages).
- **Visible coverage.** `coverage` shows the lines no case executes; `gate --min-coverage` makes it part of done.
- **Any module style.** `integrate` rewires ES modules, CommonJS, TypeScript and Python, sync or async.
- **Agent-ready.** `zig-anything mcp` exposes every command as an MCP tool.

## Performance

`bench` times both sides on the same recorded inputs and reports the result even when the port is slower.

| Unit | Original | Per call | One process, all cases |
| --- | --- | --- | --- |
| [`levenshtein`](examples/levenshtein-py) (253 cases) | Python 3.12 | 51.1 µs → 0.31 µs (164×) | 134.6 ms → 6.5 ms (20.7×) |
| [`fuzzyScore`](examples/fuzzy-js) (288 cases) | Node.js 24, V8 JIT | 61.3 ns → 32.5 ns (1.9×) | 43.6 ms → 6.9 ms (6.3×) |

Ryzen 7 5700X, Windows 11, Zig 0.17.1, median of 5 runs. Crossing languages has a cost: through the Python extension `levenshtein` is 115× faster, not 164×, and a 70 ns `fuzzyScore` is slower through the Node addon than in place. Port whole hot paths, not tiny functions. [Methodology and reproduce commands](docs/GUIDE.md#benchmarks).

## Requirements

| For | You need |
| --- | --- |
| Building and verifying ports | Zig 0.17.1 (pinned; [why Zig and the version policy](docs/GUIDE.md#why-zig)) |
| Recording JavaScript | Node.js 22.6+ |
| Recording TypeScript | Node.js 23.6+, or a configured loader |
| Recording Python | Python 3.8+ |
| Recording C | nothing more: it is compiled with `zig cc` |
| Recording Rust, Java, Kotlin, C#, Swift, Ruby, PHP or PowerShell | that language's own [toolchain](docs/GUIDE.md#languages) |

## Limits

A passing gate means "equal on every recorded case", not "proven equal". Use `coverage` and `fuzz` to find gaps, and put domain inputs in `inputs.jsonl`. Function units take and return JSON values; file, network and database effects are not compared. `bridge` and `integrate` work for JavaScript, TypeScript and Python; in the other languages you call the finished port yourself. [Full list](docs/GUIDE.md#scope-and-limitations).

## Documentation

[Guide](docs/GUIDE.md) · [Architecture](docs/ARCHITECTURE.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md)

## License

[MIT](LICENSE). Ports and generated code in your repository are yours.
