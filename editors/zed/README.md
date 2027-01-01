# ziglint for Zed

Experimental Zed extension for the experimental `ziglint lsp` server. It
registers `ziglint` for Zig next to zls; it does not replace zls and does not
provide formatting.

## Build

```sh
just zed-build
```

This uses a temporary Rust toolchain and the `wasm32-wasip2` target. It writes
`editors/zed/extension.wasm`.

## Install

Run `zed: install dev extension` and select `editors/zed`.

The extension does not bundle ziglint. It finds `ziglint` on `PATH` and
launches `ziglint lsp`; for a remote project, ziglint must be installed on the
remote host. If it is somewhere else, set the binary in Zed settings:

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

Then enable both servers for Zig:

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

Do not add generic `source.organizeImports`: zls offers its own organizer and
the two orders disagree. Do not add generic `source.fixAll` unless zls starts
offering one; ziglint's action is the `.ziglint` kind.

## Experimental

The language server and this extension are experimental. The action kinds and
the server surface can change. A bundled subdirectory installs as a dev
extension; publishing through Zed's extension registry may need a root
extension repository.
