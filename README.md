<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="ziglint" height="48">
  </picture>
</h1>

Opinionated linting to keep your agent in check.

A compiler does not care that a function is named `MyBadName`, that an import is unused, or that a materialized type hides a private one. An agent learns the same way, from the error it gets, and there is no error to get. ziglint reads the AST that `std.zig.Ast` gives it and reports the 39 things the house style says are wrong, each with a note that says why.

It ships as one static binary with no C dependencies, runs on the Zig tree you point it at, and prints one line per finding: `Z024: src/Linter.zig:31: line exceeds 120 bytes (252 bytes)`. `--fix` applies the edits the fixers know and re-checks what is left.

## What is in it

- [Rules](https://baskingspot.dev/ziglint/#rules): what the 39 checks cover, and how `--only` and `--ignore` pick one. The [rule reference](https://baskingspot.dev/ziglint/rules/) has the note for each.
- [Inline ignores](https://baskingspot.dev/ziglint/#inline-ignores): `// ziglint-ignore: Z001` silences one rule on one line, so a deliberate exception costs one line of prose.
- [Reading a rule](https://baskingspot.dev/ziglint/#reading-a-rule): `ziglint --explain Z024` prints the note in the terminal, and `--list-rules` prints every code and title.
- [Zig module](https://baskingspot.dev/ziglint/#use-it-from-zig): `@import("ziglint").lint` runs the rules in your own tool and returns the findings.
- [Language server](https://baskingspot.dev/ziglint/#language-server): experimental `ziglint lsp` publishes diagnostics and fixes beside zls, with Zed and Neovim setup.

Not implemented:

- An autofix for every rule. `--fix` covers the ones whose edit is mechanical; the rest name the line and leave the edit to you.
- A layout engine. `zig fmt` owns layout; `ziglint fmt` sorts imports and then runs `zig fmt`.
- A rule over what a parse cannot see: a name built at comptime, a type that exists only after instantiation, or a generated file.
- A stable language server. `ziglint lsp` is experimental; see [Language server](https://baskingspot.dev/ziglint/#language-server).

## Install

ziglint runs `zig` to find the standard library it lints against, so `zig` must be on `PATH`. `--zig-lib-path` points it at another lib directory.

With Homebrew, on macOS or Linux:

```sh
brew install --cask baskingspot/tap/ziglint
```

With mise:

```sh
mise use -g github:baskingspot/ziglint
```

With Nix:

```sh
nix run github:baskingspot/ziglint -- src
```

Each [release](https://github.com/baskingspot/ziglint/releases) has a tarball for `linux-x64`, `linux-arm64`, and `macos-arm64`, a zip for `windows-x64`, and a `SHA256SUMS` file. The archives are attested, so check a download with `gh attestation verify FILE -R baskingspot/ziglint --signer-repo baskingspot/gh-actions`.

From source:

```sh
zig build install -Doptimize=fast --prefix $HOME/.local
```

## Formatter

`ziglint fmt` is the formatting command: it applies Z039, then runs the
project's `zig fmt`. With no paths it uses the paths in `.ziglint.zon`, or the
current directory when there is no config. It formats `.zig` and `.zon`, writes
the files, and applies Z039 only to the lint paths. Pass paths to format files
outside that set; they get layout without import sorting.
`ziglint fmt --check` lists the files that would change and exits 1.
`ziglint fmt --stdin` is the editor form: it reads the buffer and writes the
result. It never adds or removes an import.

In a repo, `just fmt` is `ziglint fmt`, and `just lint` is `ziglint` plus
`ziglint fmt --check`. The 1.0 config adds a separate format scope so a repo can
format generated or vendored files without linting them.

```json
{
  "languages": {
    "Zig": {
      "formatter": {
        "external": { "command": "ziglint", "arguments": ["fmt", "--stdin"] }
      },
      "format_on_save": "on"
    }
  }
}
```

Do not put generic `source.organizeImports` in `code_actions_on_format`;
zls's order differs. The language server exposes
`source.organizeImports.ziglint` for that.

## Language server (experimental)

`ziglint lsp` speaks LSP over stdio. It publishes diagnostics, quick fixes,
fix-all, and organize imports; zls keeps formatting and navigation. The
[guide](https://baskingspot.dev/ziglint/#language-server) has the Zed and
Neovim setup. The Zed extension source is in `editors/zed`; build it with
`just zed-build`.

## Documentation

- [The guide](https://baskingspot.dev/ziglint/): install, run, configure, and what the rules cover.
- [The rule reference](https://baskingspot.dev/ziglint/rules/): every rule with its note and its examples, generated from `src/docs/rules/`.
- [The changelog](https://baskingspot.dev/ziglint/changelog/): the notes from each release.

## Work on it

```sh
just ci
```

Direnv loads the dev shell from `.envrc`, which provides the toolchain and the site tools. `just` lists the recipes, `just ci` runs what CI runs, `just lsp-smoke` exercises the language server, `just zed-build` builds the experimental Zed extension, `just guide` serves the guide with live reload, and `just doc` builds the whole site into `zig-out/site/ziglint/`. The rule and changelog pages are generated by `zig build site`.

## License

MIT. See `LICENSE`. The logo files in `docs/static/` are baskingspot marks and are not covered by it. See `docs/static/LICENSE`.

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img
src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg"
alt="baskingspot" height="24"></a>
