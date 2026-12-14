# LSP branch notes

Status: experimental branch, 2026-12-14. This branch implements the first
usable slice of `docs/slop/lsp-scope.md`. It is not released.

## Build and run

```sh
zig build -Doptimize=fast
./zig-out/bin/ziglint lsp
```

The server speaks LSP over stdin and stdout. It never writes diagnostics to
stdout outside the protocol.

## Zed

Zed does not accept a language server from settings alone. The `lsp` object
only configures servers that a built-in adapter or an extension has registered,
and `language_servers` only orders or disables those registered servers. A
config-only `lsp.ziglint` is rejected.

The test extension lives at `~/code/baskingspot/ziglint-zed-dev`. It registers
`ziglint` for the existing Zig language, alongside the official Zig extension.
It launches `/Users/matt/code/baskingspot/ziglint/zig-out/bin/ziglint lsp`.
Install it in Zed with `zed: install dev extension` and select that directory.
The compiled `extension.wasm` is already at the extension root.

Settings after the extension is installed:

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

No `lsp.ziglint` block is needed; the extension launches the branch binary.
If the binary path changes, edit `src/lib.rs` in the extension and rebuild:

```sh
nix shell nixpkgs#rustup -c sh -c '
  export RUSTUP_HOME=/tmp/ziglint-rustup
  export CARGO_HOME=/tmp/ziglint-cargo
  rustup target add --toolchain stable wasm32-wasip1
  rustup run stable cargo build --release --target wasm32-wasip1
'
cp target/wasm32-wasip1/release/ziglint_zed.wasm extension.wasm
```

The `.ziglint` action kinds let on-save formatting select ziglint's actions
without also selecting zls's generic `source.organizeImports`. The server also
answers the generic kinds when a client asks for them. If Zed ignores the
custom kinds, replace them with `source.fixAll` and `source.organizeImports`,
and expect zls to offer its own organize-imports action as well.

Do not keep both the external `ziglint fmt --stdin` formatter and the LSP
organize action on save. zls keeps the formatter role; the LSP only changes
imports when the editor asks for the ziglint action.

## What works

- `initialize`, `initialized`, `shutdown`, and `exit`.
- Full-text `didOpen` and `didChange`, plus incremental partial changes.
- Push diagnostics with rule code, rule-page link, source, and UTF-16 ranges.
- Quick fixes for every diagnostic that carries a fix.
- `source.fixAll.ziglint` for all fixable rules except Z039.
- `source.organizeImports.ziglint` for Z039 only.
- `.ziglint.zon` is loaded per document. Disabled rules are filtered.
- A file outside the configured paths is not filtered yet; the scope check is
  still to come.

## Limits

- Diagnostics use the local linter, not the CLI's module graph and type
  resolver. Rules that need semantics, such as Z011 and Z035, can be missing.
- There is no debounce or cancellation. Every change lints immediately.
- Config changes are not watched. Reopen the document to reload
  `.ziglint.zon`.
- Quick fixes and source actions replace the whole document with one text
  edit. The result is the same text the CLI would write, but the edit is not
  minimal.
- Z040, the unused-ignore rule, is not implemented yet.
- There is no pull diagnostics, multi-root workspace, or formatting capability.
  Those are deliberate.

## Next

1. Test the server in Zed with zls running beside it.
2. If the editor loop is comfortable, decide whether the dev extension becomes
   its own `zed-ziglint` repo or joins the official Zig extension.
3. Add the module graph and type resolver once the editor loop is comfortable.
4. Implement Z040 and expose its fix through the same actions.
5. Add a debounce if a large file makes typing visible.
6. Decide whether the server should filter by `.ziglint.zon` paths or let the
   editor open whatever it wants.
