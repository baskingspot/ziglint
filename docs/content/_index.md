+++
title = "ziglint"
+++

Opinionated linting to keep your agent in check.

A compiler does not care that a function is named `MyBadName`, that an import
is unused, or that a materialized type hides a private one. An agent learns
the same way, from the error it gets, and it cannot get one that does not
exist. ziglint is the second reader: 43 rules over the AST, each with a test,
and each with a note that says why the rule exists.

- [Rules](#rules): what the 43 checks cover, and how to turn one off. The [rule reference](rules/) has the note for each.
- [Inline ignores](#inline-ignores): one comment silences one rule on one line, so a deliberate exception costs one line of prose.
- [Reading a rule](#reading-a-rule): `ziglint --explain Z024` prints the note in the terminal, and `--list-rules` prints every code and title.
- [Language server](#language-server): experimental `ziglint lsp` publishes diagnostics and fixes beside zls, with Zed and Neovim setup.
- [Use it from Zig](#use-it-from-zig): `@import("ziglint").lint` runs the rules in your own tool and returns the findings.
- [Machine-readable output](#machine-readable-output): `--format=json` prints one JSON object per finding on stdout, for a tool that merges its own checks.
- [Limits](#limits): a fix for some rules and not others, and nothing a parse cannot see.

# Getting started

## Install

ziglint runs `zig` to find the standard library it lints against, so `zig` must
be on `PATH`. `--zig-lib-path` points it at another lib directory.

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
nix run github:baskingspot/ziglint
```

Each [release](https://github.com/baskingspot/ziglint/releases) has a tarball
for `linux-x64`, `linux-arm64`, and `macos-arm64`, a zip for `windows-x64`, and
a `SHA256SUMS` file. The archives are attested, so check a download with:

```sh
gh attestation verify FILE -R baskingspot/ziglint --signer-repo baskingspot/gh-actions
```

From source:

```sh
zig build install -Doptimize=fast --prefix $HOME/.local
```

## Run it

With no arguments, ziglint reads `.ziglint.zon` in the current directory or the
nearest one above it, and lints the paths that file lists:

```console
$ ziglint
Z024: src/Linter.zig:31: line exceeds 120 bytes (252 bytes)
```

One line per finding on stderr, `CODE: path: line: what it saw`. The exit
status is 1 when a finding exists or when an input cannot be examined, and 0
otherwise, so a CI job is one line. Pass paths to override the config:

```sh
ziglint src build.zig
```

`--format=json` emits the findings as JSON objects on stdout instead; see
[Machine-readable output](#machine-readable-output).

Directory walks skip hidden paths, `zig-cache`, `zig-out`, and `zig-pkg`, and
paths matched by the root `.gitignore`.

## Fix it

`--fix` applies the edits rules can make on their own, then reports what is
left. A file is written only when the edited result parses, and the output is
re-rendered with Zig's formatter, so fixed files stay `zig fmt` clean:

```sh
ziglint --fix
ziglint --fix --only Z024 src
```

The rules with a fix are Z007, Z013, Z018, Z024, Z025, Z029, Z034, Z039, Z043, and Z045. A
rule without one keeps reporting.

## Configure it

`.ziglint.zon` is a plain Zig object:

```zig
.{
    .paths = .{ "src", "build.zig" },
    .rules = .{
        .Z024 = .{ .max_length = 100 },
        .Z033 = .{ .enabled = true },
        .Z042 = .{ .enabled = true },
    },
}
```

A rule with settings takes its own fields; `ziglint --explain RULE` prints the
ones that rule has and the values your file overrides. A rule without a
`config` line in the note takes only `.enabled`.

## Formatter

`ziglint fmt` applies Z039, then runs the project's `zig fmt` for `.zig` and
`.zon`. With no paths it uses the paths in `.ziglint.zon`, or the current
directory when there is no config. Z039 applies only to the lint paths; pass
paths to format files outside that set without sorting them.
`ziglint fmt --check` lists the files that would change and exits 1.
`ziglint fmt --stdin` is the editor form: it reads the buffer and writes the
result. It never adds or removes an import.

In a repo, `just fmt` is `ziglint fmt`, and `just lint` is `ziglint` plus
`ziglint fmt --check`. The 1.0 config adds a separate format scope so a repo can
format generated or vendored files without linting them.

Use `ziglint fmt --stdin` for save:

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
zls's order differs, and the two would fight. The language server exposes
`source.organizeImports.ziglint` for that.

# Rules

Every rule reads the AST that `std.zig.Ast` gives it, plus a module graph built
from `build.zig` and a type resolver for the rules that need one. The [rule
reference](rules/) has the note for each code, and the examples in a note are
the examples the doc tests run.

A rule that is on by default runs unless the config disables it; Z033 and
Z042 are off by default. `--only` runs nothing else (including a rule that is
off by default), and `--ignore` drops one rule:

```sh
ziglint --only Z011 src
ziglint --ignore Z024 --ignore Z033 src
```

# Inline ignores

One comment silences one rule for one line or one declaration:

```zig
fn MyBadName() void {} // ziglint-ignore: Z001
```

```zig
// ziglint-ignore: Z001
fn AnotherBadName() void {}
```

An ignore names one code. Two codes take two comments, and a comment that
names no code silences nothing.

A block silences a rule between a start and an end marker. The end is optional;
an unterminated block runs to the end of the file:

```zig
// ziglint-ignore-start: Z024
const table = [_][]const u8{ "one", "two", "three", "four", "five" };
// ziglint-ignore-end: Z024
```

Both markers take a comma or space separated rule list, and `all` for every
rule. Blocks nest, and `--fix` skips ignored lines.

# Reading a rule

```console
$ ziglint --list-rules
Z001  Function names should be camelCase
Z002  Avoid initialized variables that look like named discards
...
$ ziglint --explain Z024
Z024: Line exceeds maximum length
...
```

`--explain` prints the note that the code carries, with the settings your
project overrides first. The note is markdown, so it reads the same in the
terminal and on the [rule reference](rules/).

# Language server

`ziglint lsp` is an experimental language server. It speaks LSP over stdio,
publishes ziglint's diagnostics, and offers the fixes the CLI already knows: a
quick fix for each diagnostic, `source.fixAll.ziglint`, and
`source.organizeImports.ziglint`. It does not format, complete, or navigate.
zls keeps those jobs; run both servers for Zig.

Diagnostics use the same module graph, type resolver, and `.ziglint.zon` scope
as the CLI. The server lints `.zig` files in the configured paths and ignores
`.zon` files. `source.fixAll.ziglint` leaves Z039 to the organize action.

The server and its custom action kinds are experimental. They can change
between 0.x releases. Run `ziglint lsp` with `ziglint` on `PATH`; the server
runs `zig env` to find the standard library.

## Zed

The extension source is in
[`editors/zed`](https://github.com/baskingspot/ziglint/tree/main/editors/zed).
It is an experimental dev extension, not a published registry extension. Build
it with `just zed-build`, then run `zed: install dev extension` and select
`editors/zed`. The extension launches `ziglint lsp` from `PATH`; for a local
build, set the path in Zed settings:

```json
{
  "lsp": {
    "ziglint": {
      "binary": {
        "path": "/absolute/path/to/ziglint",
        "arguments": ["lsp"]
      }
    }
  }
}
```

Enable both servers and use only the ziglint action kinds:

```json
{
  "languages": {
    "Zig": {
      "language_servers": ["zls", "ziglint"],
      "code_actions_on_format": {
        "source.fixAll.ziglint": true,
        "source.organizeImports.ziglint": true
      }
    }
  }
}
```

Do not add generic `source.organizeImports`: zls's organizer and Z039 disagree,
and the two would fight. The bundled subdirectory installs as a dev extension;
publishing through Zed's extension registry may need a root extension repository
later.

## Neovim

Neovim 0.11 starts both servers without an extension:

```lua
vim.lsp.config("ziglint", {
  cmd = { "ziglint", "lsp" },
  filetypes = { "zig" },
  root_markers = { ".ziglint.zon", "build.zig.zon", ".git" },
})

vim.lsp.enable("ziglint")
```

Keep the zls setup you already use; `vim.lsp.enable({ "zls", "ziglint" })`
enables both when zls is configured with `vim.lsp.config`. If `nvim-lspconfig`
starts zls, keep that setup and add the ziglint config above.

The server uses the `root_markers` root as its workspace root, so the
`.ziglint.zon` paths resolve even when Neovim's current directory is elsewhere.
The custom action kinds work through `vim.lsp.buf.code_action`.

For organize imports before a write, request only the ziglint kind and apply
the edit synchronously:

```lua
local function ziglint_action(kind)
  local bufnr = vim.api.nvim_get_current_buf()
  if #vim.lsp.get_clients({ bufnr = bufnr, name = "ziglint" }) == 0 then
    return
  end

  local params = vim.lsp.util.make_range_params(bufnr, "utf-16")
  params.context = { only = { kind }, diagnostics = {} }
  local responses = vim.lsp.buf_request_sync(
    bufnr,
    "textDocument/codeAction",
    params,
    1000
  )

  for _, response in pairs(responses or {}) do
    for _, action in ipairs(response.result or {}) do
      if action.edit then
        vim.lsp.util.apply_workspace_edit(action.edit, "utf-16")
      end
    end
  end
end

vim.api.nvim_create_autocmd("BufWritePre", {
  pattern = "*.zig",
  callback = function()
    ziglint_action("source.organizeImports.ziglint")
  end,
})
```

Use `source.fixAll.ziglint` for the same path when you want all fixes without
Z039. Do not request generic `source.organizeImports`; zls's organizer will
answer too.

# Use it from Zig

A tool that adds its own checks can run ziglint's rules itself. Add the
package with `zig fetch --save https://baskingspot.dev/ziglint/v0.14.0.tar.gz`,
and import its module in `build.zig`:

```zig
const ziglint = b.dependency("ziglint", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("ziglint", ziglint.module("ziglint"));
```

`lint` takes the files to lint together and returns what the command would
report for them:

```zig
const found = try ziglint.lint(gpa, arena, io, &.{
    .{ .path = "src/main.zig" },
    .{ .path = "src/root.zig" },
}, .{
    .rules = .{ .Z024 = .{ .max_length = 100 } },
    .zig_lib_path = zig_lib_path,
});
for (found) |d| std.debug.print("{s}:{d}: {s}\n", .{ d.path, d.line, d.message });
```

Give a file a `source` to lint a buffer instead of what is on disk. Without
`zig_lib_path`, the `lib_dir` that `zig env` prints, rules that need `std`'s
types find less. `lint` does not read `.ziglint.zon`: `ziglint.Rule.Config` is
the type of its `rules` field, for a tool that keeps its settings elsewhere.

You cannot add a rule to ziglint this way. Run your own checks next to it, and
report both.

# Machine-readable output

`ziglint --format=json` prints one JSON object per finding on stdout:

```console
$ ziglint --format=json src
{"code":"Z001","path":"src/main.zig","line":42,"column":8,"message":"function 'BadName' should be camelCase"}
```

The five keys are `code`, `path`, `line`, `column`, and `message`. They are the
stable shape of the format: a minor release can add keys, and a rename or
removal waits for a major release. `path` is the path as the text output
prints it, relative to the project root when one is found. Within a file,
findings are ordered by line, then column. A clean run prints nothing.

The exit status is the same as the text output: 1 when a finding exists or an
input cannot be examined, and 0 otherwise. Errors and `--verbose` timings stay
on stderr, so stdout is only the JSON lines.

The flags compose as they do for text output. `--only`, `--ignore`, inline
ignores, and `.ziglint.zon` decide which findings appear. `--fix` applies the
fixes first and prints whatever remains. `--zig-lib-path` changes which types
resolve. A tool that merges its own checks can run `ziglint --format=json src`,
parse one object per line, add its own findings, and exit nonzero when either
side finds something.

# Limits

- Not every rule has a fix. A finding always names the line and the rule.
- Layout is `zig fmt`'s. `ziglint fmt` sorts imports and then runs `zig fmt`, so it cannot disagree with the formatter.
- A rule reads what a parse can see. A name built at comptime, a type that only exists after instantiation, and a generated file are out of reach.
- The rules are opinions. A project that disagrees turns one off in `.ziglint.zon` and says why in the commit that does it.
