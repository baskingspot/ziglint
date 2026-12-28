# LSP support: scope and proposal

Status: originally a proposal; implemented experimentally as `ziglint lsp` and being readied for a release. This sheet remains the design rationale. Date: 2026-12-14.

## The question

ziglint already runs as a command: lint, fix, format imports, and explain a
rule. Editors still have to shell out for formatting, and they cannot show
ziglint diagnostics or offer its fixes while a file is open. zls shows compiler
diagnostics and formats with `zig fmt`, but it does not own ziglint's import
order or the fixes ziglint computes.

The proposal is a small language server, started as `ziglint lsp`, that runs
next to zls. It publishes lint diagnostics and offers the same fixes as the
command. It does not try to become a second zls.

## Recommendation

Build an add-on language server, not a replacement language server.

- New command: `ziglint lsp`, speaking LSP over stdin and stdout.
- Library: `zigtools/lsp-kit`. It supplies the protocol types, the Content-Length
  transport, a small request/notification loop, and UTF-8/16/32 position
  conversion. zls uses it. The server still owns the document store, workspace
  state, diagnostics, and code actions.
- First useful increment: open/change/close, publish diagnostics, and the
  `source.organizeImports.ziglint` code action.
- Second increment: quick fixes, `source.fixAll.ziglint`, and the unused-ignore
  fix.
- Do not advertise completion, goto, hover, symbols, semantic tokens, rename, or
  formatting. zls owns those. Two servers that format the same document create
  a formatter conflict and a bad on-save race.

The server is a consumer of the existing linter and fixer. It must not carry a
second copy of rule logic. A test must prove that the edits a code action
returns produce the same bytes as the CLI fix.

## What the current code gives us

The pieces exist; the hard part is making them addressable without a file write.

- `Linter.Diagnostic` has the path, line, column, rule, context, and a group of
  `Fix` byte edits. The reporter prints it; `--fix` consumes the fixes.
- `fixer.fixSource` runs fix passes over an in-memory source and returns the new
  text. It already refuses to write when the result does not parse, and it
  repeats passes because one fix can expose a shorter line.
- `formatBuffer` with `sort_imports` applies only Z039 through the fixer, then
  runs `zig fmt`. The first half is exactly the organize-imports edit the
  language server needs.
- `Config` and `FileConfig` load `.ziglint.zon` and carry the lint path scope.
- `ModuleGraph` and `TypeResolver` already give the CLI the semantic context for
  rules such as Z011 and Z035.

The gaps:

1. `Diagnostic` has a start line and column but no end range and no byte
   offsets. LSP needs a range, and the editor needs UTF-16 positions by default.
2. `--fix` is file-oriented. The language server needs an in-memory result and
   per-diagnostic fix selection.
3. Ignore directives are applied, but the linter does not record which directive
   suppressed a diagnostic. That record is required for an unused-ignore rule.
4. There is no document store, workspace/config cache, or LSP command.

## What the precedents do

| Tool | Model | Diagnostics | Code actions | Formatting | Notes |
| --- | --- | --- | --- | --- | --- |
| ruff server | Standalone lint/format server; editor adds it next to Pyright | Pull (`textDocument/diagnostic`) | Quick fix, fix all, organize imports, noqa | Yes | One-shot lint per edit; background worker pool; diagnostics carry fix data |
| Biome | Built-in LSP for a formatter and linter | Diagnostics | Quick fix, fix all, organize imports | Yes | Fix-all excludes organize imports unless requested |
| zls | Full Zig language server | Push | Code actions, format with `zig fmt` | Yes | Owns completion, goto, symbols, semantic tokens |
| golangci-lint | Third-party `golangci-lint-langserver` runs the CLI and parses JSON | Push | None | No | Simple adapter; no quick fixes and no organized imports |
| ty | Type checker LSP | Pull | Type-aware actions | No | Not a linter add-on |

The useful pattern is ruff and Biome, not golangci-lint. ruff and Biome treat
fixes and organize imports as first-class code actions. The golangci adapter
proves that wrapping a command is easy, and that it leaves most of the value on
the table.

ruff and Biome both separate `source.fixAll` from `source.organizeImports`.
Biome filters organize imports out of fix-all unless the client explicitly
requested that source action. ziglint should do the same. A user who runs
`source.fixAll.ziglint` on save must not silently get Z039's import order unless
they also enabled organize imports.

zls already formats with `zig fmt`. ziglint's extra formatter work is Z039, and
that belongs in a code action. The external `ziglint fmt --stdin` command can
stay for editors that have no code-action-on-save support, but the language
server should not claim `textDocument/formatting`.

## The LSP library

`zigtools/lsp-kit` is the ecosystem library the question referred to.

- MIT, Zig 0.17, no package dependencies, version 0.1.0 on `main`.
- It provides `lsp.types` generated from the LSP MetaModel, the JSON-RPC
  Content-Length transport, a `basic_server.run` loop with type-driven handler
  dispatch, and `lsp.offsets` for UTF-8, UTF-16, and UTF-32 positions.
- zls uses it. The zls server is a full reference implementation of the same
  building blocks.
- `basic_server.run` explicitly leaves many LSP details to the server. It does
  not give us a document store, workspace folders, diagnostics publishing, or
  code-action computation. Those are our code.

Alternatives:

- `zigjr` is a capable MIT JSON-RPC library, but it has no LSP types. We would
  still write the protocol surface.
- `ziglibs/zig-lsp` is archived and superseded by lsp-kit.
- `zls-as-lib` is an archived demo. zls is a full server, not a dependency.
- Rust's `tower-lsp` and `lsp-server` are not embeddable in a Zig binary.

Pin lsp-kit to a commit in `build.zig.zon`, not a branch. Its API is young. Add
it as a normal dependency and refresh the Nix package-set hash in
`nix/package.nix` with `just nix-hash`. The license and the generated LSP types
are compatible with ziglint's MIT license.

## Feature scope

### Must ship

- Lifecycle: `initialize`, `initialized`, `shutdown`, `exit`.
- Document sync: `textDocument/didOpen`, `didChange`, `didClose`. Start with full
  text sync. Zig source files are small, and one full reparse keeps the server
  simple.
- Diagnostics: `textDocument/publishDiagnostics`, versioned. Publish on open,
  debounce changes, publish on save, clear on close.
- Configuration: find `.ziglint.zon` at the workspace root, load the same
  `FileConfig` as the CLI, and honor its lint paths. A file outside the lint
  scope gets no ziglint diagnostics.
- Code actions:
  - `quickfix` for each diagnostic with a fix.
  - `source.fixAll.ziglint` for all fixable rules except Z039.
  - `source.organizeImports.ziglint` for Z039 only.
- The existing fixes: Z007, Z013, Z018, Z024, Z025, Z029, Z034, and Z039.
- UTF-16 positions by default, with the client's negotiated position encoding.
- Tests for lifecycle, document updates, diagnostics, code action edits, and
  configuration scope.

### Should ship in the same effort

- `workspace/didChangeWatchedFiles` for `.ziglint.zon`, so a config edit
  refreshes open documents.
- Version guards and a latest-wins debounce. A stale lint result must never
  replace a newer document's diagnostics.
- Diagnostic `code` set to `Z0xx`, `source` set to `ziglint`, and
  `codeDescription.href` pointing at the rule page on baskingspot.dev.
- Command-palette counterparts: `ziglint.applyFixAll` and
  `ziglint.applyOrganizeImports`. Some clients invoke commands instead of code
  actions.
- The unused-ignore rule and its fix, described below.
- Editor setup notes for Zed, Neovim, Helix, and a generic LSP client.
- A protocol test harness that speaks Content-Length over pipes.

### Could ship later

- Pull diagnostics through `textDocument/diagnostic`.
- `codeAction/resolve`, when a fix is expensive enough to defer.
- Multiple workspace folders and per-folder configuration.
- Hover that shows the rule note when the cursor is on a diagnostic code. This
  duplicates zls hover, so it is low priority.
- A formatting provider, only if the editor can give ziglint the formatter role
  without fighting zls. The default answer is no.

### Will not ship

Completion, declaration, definition, references, document or workspace symbols,
semantic tokens, inlay hints, folding ranges, selection ranges, signature help,
rename, call hierarchy, notebooks, file operations, sockets, and telemetry.
Those are zls's job or are outside the tool's purpose.

## Architecture

```
src/lsp/
  servers.zig       handler struct, capability table, request routing
  documents.zig     URI -> text, version, language id, workspace root
  workspace.zig     root discovery, .ziglint.zon load, path scope
  diagnostics.zig   lint run, version guard, publishDiagnostics
  actions.zig       quick fix, fix all, organize imports, unused ignore
  convert.zig       byte offsets <-> UTF-16 positions, diagnostics, text edits
  main.zig          Transport setup and basic_server.run
```

`src/main.zig` grows one subcommand, `lsp`. The LSP module imports `Linter`,
`fixer`, `import_order`, `Config`, and `ModuleGraph`. It does not import the CLI
or print to stdout. Logs go to stderr.

### Document store

One entry per open document:

- URI, version, language id, text, workspace root.
- Cached `.ziglint.zon` and `FileConfig` per root.
- No parsed tree. The linter parses the current text each run.

Full sync is deliberate. Incremental sync would require a rope and a stable
line index. ziglint's linter is one-shot, and a full reparse is simpler to
prove correct. If a ten-thousand-line file takes about 170 ms today, a 150–250 ms
debounce keeps typing responsive enough for the first version.

### Lint flow

1. `didOpen` stores the text and starts an immediate lint.
2. `didChange` replaces the text, updates the version, and schedules a debounced
   lint.
3. The lint runs the same `Linter` and semantic setup as the CLI. The result
   carries the document version.
4. If the version is still current, publish diagnostics. If not, drop the
   result.
5. `didClose` removes the document and publishes an empty diagnostic list.

The first version runs on the main loop. `basic_server.run` reads one message at
a time. A large file can block the loop for the duration of one lint. That is
acceptable while the measured worst case is under 200 ms. A background worker
and cancellation can follow if the benchmark says otherwise.

### Diagnostics

The current `Diagnostic` has `line` and `column` but no end. Add byte offsets
and an end offset, or derive both at report time. Convert with
`lsp.offsets.locToRange` and the negotiated encoding. Add tests with non-ASCII
identifiers, string contents, and CRLF input. The linter already skips CRLF in
the fixer; diagnostics still need correct positions.

A diagnostic carries:

- `range`, `severity`, `code`, `codeDescription`, `source`, `message`.
- `data` only when a deferred code action needs a fix key.

Severity is a product decision. A lint finding is not a compiler error, so the
default should be `Warning`. A future config can raise selected rules to
`Error`. The CLI exit status remains the CI gate.

### Fixes and code actions

The language server needs three pure operations:

- `fixAll(source, config, filter)` returns the new source and the applied rule
  set. It wraps `fixer.fixSource` and excludes Z039 when the caller is
  `source.fixAll`.
- `organizeImports(source, config)` runs the Z039 half of `formatBuffer`,
  without `zig fmt`. It returns the new source.
- `fixDiagnostic(source, diagnostic)` applies one diagnostic's fix group. The
  fixer already keeps fixes in groups because some edits are only correct as a
  set.

Each operation returns source edits in byte offsets. The LSP layer converts them
to `TextEdit` with the document's line index. A code action returns a
`WorkspaceEdit` with a single document change. The server never writes a file.

Quick fix titles should name the action, not repeat the diagnostic. For
example: "Remove unused import", "Wrap the line", "Organize imports". Use the
diagnostic's rule note for the full explanation.

`source.organizeImports` should be offered even when the file has no
diagnostics. An already sorted file produces no edit, and the client gets no
action or a no-op action. The editor's on-save path must not fail when there is
nothing to do.

`source.fixAll` and `source.organizeImports` are separate. `source.fixAll` must
not sort imports. If a client asks for the generic `source.fixAll` kind, return
the `source.fixAll.ziglint` action as well, the way ruff registers both kinds.

### Workspace and configuration

Find the root in this order: the LSP workspace folder that contains the file,
the nearest ancestor with `.ziglint.zon`, then the nearest ancestor with
`build.zig.zon`, then the file's directory. Load `.ziglint.zon` through the same
`FileConfig` parser as the CLI. Honor its paths. The current configuration has
one path list for both lint and format; the language server needs only the lint
scope. The 1.0 config split will make that explicit, but the first LSP can use
the current list.

A syntax error in `.ziglint.zon` should produce a `window/showMessage` or a log
entry, not a source diagnostic. Retry after the file changes.

The first version supports one workspace root. Multi-root support means a
document-to-root map and per-root config. The document store already needs the
map, so multi-root is not a large change, but it is not required to prove the
model.

### Ignore directives and the unused-ignore rule

The earlier cleanup exposed the pattern: an ignore comment outlives the rule or
the bug that needed it. A language server makes that worse, because quick fixes
and fix-all will touch old comments. The tool should be able to remove an ignore
that no longer suppresses anything.

Proposed rule: Z040, "unused ignore directive".

- During a lint, record which `LineIgnore` and `IgnoreRange` entries suppress a
  diagnostic. `isIgnored` currently returns a bool; it must also mark the
  matching entry as used.
- After the lint, report Z040 at each directive whose named rules are enabled but
  which suppressed no diagnostic.
- The fix removes the directive. For a standalone comment line, remove the
  whole line. For an inline suffix, remove the suffix and its leading spaces.
  For a block, remove the start and end markers. Start with line directives;
  block directives need nested-range tests.
- Do not report a directive when all of its named rules are disabled or filtered
  out by `--only`/`--ignore`. The directive is not proven unused; the rule is not
  running. This avoids turning a CLI filter into a wave of removals.
- If a directive names several rules and only some are unused, prune only the
  unused names. If the implementation cannot do that safely, report the
  directive and leave it alone.
- The rule should be on by default. It is a fixable lint finding, like Z039.

The command and the language server share the rule and the fix. `ziglint --fix`
removes obsolete directives. `source.fixAll.ziglint` includes the same removal.
The rule is independently useful before the LSP lands, and it is a good first
exercise for per-diagnostic fixes and fix-all in the server.

## Editor integration

The server starts with `ziglint lsp` and uses stdio. The installed ziglint
binary is the server; there is no separate download.

Zed, with zls as the language server and ziglint as the add-on:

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

The exact Zed key and the whether a second language server can receive
`code_actions_on_format` must be checked in an editor spike before the server
work starts. If Zed cannot route the source action to the second server, the
fallback is the existing external `ziglint fmt --stdin` formatter plus a
diagnostics-only server.

The external formatter and the LSP code action must not both run on save. Pick
one. The LSP path is preferable because it is incremental and does not write
the file twice. zls keeps the formatter role.

Neovim and Helix can use the same server through their LSP configuration. They
get diagnostics and code actions; no ziglint-specific extension is required.

## Testing and acceptance

The first usable increment is accepted when:

- `ziglint lsp` starts, initializes, and shuts down cleanly over a pipe.
- `didOpen` and `didChange` publish current diagnostics with correct UTF-16
  ranges.
- A file outside the `.ziglint.zon` paths gets no diagnostics.
- `source.organizeImports.ziglint` returns edits that equal the CLI's Z039-only
  output.
- `source.fixAll.ziglint` returns edits that equal `ziglint --fix` for the same
  source, with Z039 excluded.
- Quick fixes apply only the selected diagnostic's fix group.
- A stale lint result is dropped after a newer document version.
- The server never writes to the file and never prints to stdout outside the
  protocol.
- The test suite covers lifecycle, protocol framing, diagnostics, code action
  edits, config reload, and non-ASCII positions.
- Zed can run zls and ziglint together; the spike records the exact settings.

The second increment is accepted when Z040 exists, `--fix` removes unused
directives, the server offers the removal as a quick fix, and fix-all includes
it.

## Risks and open questions

- **zls overlap.** zls owns formatting and completion. The add-on model is only
  as good as the editor's ability to run two servers and route code actions.
  Spike Zed before implementing.
- **Fix safety.** ziglint fixes are mechanical today. Z039 changes order by
  design. If an unsafe class appears, the LSP needs a safety flag and fix-all
  must skip unsafe fixes. Do not invent that distinction until a rule needs it.
- **Diagnostics severity.** Warnings keep the editor calm; errors make import
  order look like a compiler failure. The recommendation is warnings. Decide
  before the first editor release.
- **Position encoding.** UTF-16 is mandatory for servers; lsp-kit handles it.
  The tests must include non-ASCII to catch an accidental byte-offset range.
- **Single-threaded linting.** The first version can block the loop for one lint.
  Measure a large file. Add a worker only if the measurement crosses the
  debounce budget.
- **lsp-kit maturity.** It is a small, young library used by zls. Pin a commit,
  keep the protocol types behind our own `src/lsp` boundary, and keep the
  upgrade diff small.
- **Config split.** The current `.ziglint.zon` has one path list. The 1.0 config
  will split lint and format scopes. The LSP only needs lint paths; do not block
  the server on the config rename.
- **Unused ignore semantics.** A directive for a disabled rule is not proven
  unused. The rule must respect the active rule set. A multi-rule directive
  needs name pruning or a safe refusal.
- **Command or code action.** Editors differ in how they invoke source actions.
  Support the code action kinds first; add commands only for clients that need
  them.

## Decisions for Matt

| Decision | Recommendation |
| --- | --- |
| Full server or add-on? | Add-on; no formatting, completion, or navigation. |
| Library? | `zigtools/lsp-kit`, pinned to a commit. |
| Diagnostics push or pull? | Push first; pull later if a client needs it. |
| Formatting capability? | No. zls formats; ziglint offers Z039 as `source.organizeImports`. |
| Fix-all and organize imports? | Separate kinds; fix-all excludes Z039. |
| Unused-ignore rule? | Ship Z040 before or with the server, on by default, fixable. |
| Diagnostic severity? | Warning by default. |
| First increment? | Diagnostics plus `source.organizeImports`, then quick fixes and fix-all. |
| Command shape? | `ziglint lsp`, stdio, one workspace root. |
| Editor spike? | Zed with zls and ziglint together, before the server implementation. |

## Not in this deliverable

No library dependency is added, no server code is written, and no rule is
implemented. This document is the decision input. The next step is a Zed
two-server spike and a decision on the table above.
