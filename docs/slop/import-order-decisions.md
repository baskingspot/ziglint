# Z039 import order: decision sheet

Status: implemented as Z039, using 4b with full-path alias sorting and a public re-export block. Date: 2026-12-13.

The goal is one import order, owned by ziglint, enforced as a lint error with
an autofix. `ziglint --fix` rewrites. CI runs the check. That replaces zls's
`source.organizeImports`, which is a separate rewriter with its own rules and
no way to run it in CI.

This sheet has the research, the proposed default, eight decisions with
examples, the edge cases that will be tested, and an answer table at the end.

## What the best-in-class tools do

| Tool        | What it does                                                                           | Sections                                                                     | Where it runs |
| ----------- | -------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------- | ------------- |
| `gofmt`     | Sorts consecutive import lines, preserves blank-line groups, dedupes identical imports | None                                                                         | Formatter     |
| `goimports` | Adds missing, removes unused, groups std / third-party / local prefix                  | `standard`, `default`, `prefix(...)`                                         | Formatter     |
| `gci`       | Configurable section sorter                                                            | `standard`, `default`, `prefix(...)`, `blank`, `dot`, `alias`, `localmodule` | Formatter     |
| ruff `I001` | Sorts, groups, dedupes, autofix                                                        | stdlib, third-party, first-party, local folder                               | Linter        |
| `rustfmt`   | Sorts alphabetically within each blank-line group, preserves groups                    | Preserve by default; `StdExternalCrate` optional                             | Formatter     |

Real configs:

- Prometheus and etcd use `gci` with `standard, default, prefix(<module>)`.
- Caddy adds a `prefix(.../cmd)` section first and sets `custom-order: true`.
- FastAPI only sets `known-third-party`. Most Python projects use isort
  defaults.
- pandas and airflow define custom sections (pandas splits first-party imports
  into six groups).
- ripgrep, rust-analyzer, zed, uv, and ruff use rustfmt defaults. rustfmt does
  not regroup std/external/local unless asked, and `StdExternalCrate` is
  unstable.

Two things to take from this:

1. Go and Python sort by the imported path, never by the local alias. Ruff
   sorts case-insensitively with natural-number ordering.
2. Ruff is the model for enforcement: import sorting is a lint rule with an
   autofix, and `ruff format` does not touch it. The docs say run
   `ruff check --select I --fix` and then `ruff format`.

## Proposed default

```zig
//! HTTP/2 client adapters.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const builtin = @import("builtin");
const build_options = @import("build_options");

const cli = @import("cli");
const stdx = @import("stdx");

const Config = @import("Config.zig");
const Linter = @import("Linter.zig");
const rules = @import("rules.zig");
```

The default in one paragraph (this is the shape if you take the
recommendations): one import block at the top of the file, after `//!` and any
license header. Three sections: compiler/std, modules, files. Blank line
between sections, no blank lines inside. Sort by the import string,
case-insensitive, natural order. Each direct or member import is a parent; its aliases follow, sorted by
their fully resolved path. Aliases below other code stay put. Comments
attached to a declaration move with it. No add or remove; Z007 and
Z013 still handle duplicates and unused imports.

## Decisions

Each decision has options with examples and a recommendation. Reply with the
ID you want. The recommended option is first and marked.

### 1. Sections

**1a (recommended): compiler/std, modules, files.**

```zig
const std = @import("std");
const builtin = @import("builtin");

const cli = @import("cli");
const stdx = @import("stdx");

const Config = @import("Config.zig");
const Linter = @import("Linter.zig");
```

**1b: split dependencies from local modules.**

This uses `build.zig.zon` to tell a dependency module from a module declared
in `build.zig`:

```zig
const std = @import("std");
const builtin = @import("builtin");

const cli = @import("cli");        // dependency in build.zig.zon
const stdx = @import("stdx");      // dependency in build.zig.zon

const log = @import("log");        // module declared in build.zig

const Config = @import("Config.zig");
```

Go and Python split external from local because they have manifests. Zig can
too, but it means reading `build.zig.zon` and handling module names that do not
come from there. 1b is a later refinement; it only subdivides the module
section.

**1c: separate parent-relative files.**

```zig
const std = @import("std");

const cli = @import("cli");

const Config = @import("Config.zig");
const Linter = @import("Linter.zig");

const Shared = @import("../shared/shared.zig");
```

Rust puts `self`, `super`, and `crate` in their own last group. Zig has no
module-root concept in the import string. Parent-relative imports are rare in
this org. Under 1a they stay in the file section and sort by path, which puts
`../` first.

**Pick: 1a / 1b / 1c**

### 2. Order inside the compiler/std section

**2a (recommended): `std` first, then `builtin`, `build_options`, `root`.**

```zig
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const root = @import("root");
```

**2b: alphabetical inside the section.**

```zig
const build_options = @import("build_options");
const builtin = @import("builtin");
const root = @import("root");
const std = @import("std");
```

2a matches how Zig code is written. 2b matches Rust's `alloc`, `core`, `std`
ordering, but puts `std` last and churns every file.

**Pick: 2a / 2b**

### 3. Sort key

**3a (recommended): the import string, case-insensitive, natural numbers, raw
string as tiebreak.**

Input:

```zig
const zzz = @import("zzz.zig");
const x10 = @import("x10.zig");
const Config = @import("Config.zig");
const x2 = @import("x2.zig");
const connection = @import("connection.zig");
```

Output:

```zig
const Config = @import("Config.zig");
const connection = @import("connection.zig");
const x2 = @import("x2.zig");
const x10 = @import("x10.zig");
const zzz = @import("zzz.zig");
```

`Config` before `connection` because case is ignored and `f` comes before `n`.
`x2` before `x10` because the number is compared as a number.

**3b: case-insensitive, plain lexicographic.**

Same input, but `x10` comes before `x2` because `1` sorts before `2`.

**3c: bytewise case-sensitive, like Go and Rust.**

```zig
const Apple = @import("Apple.zig");
const Zebra = @import("Zebra.zig");
const banana = @import("banana.zig");
```

All uppercase files cluster first. This is predictable if you think in ASCII,
but it looks arbitrary next to the org's mixed-case filenames.

**3d: the binding name, like zls.**

```zig
const aaa = @import("zeta.zig");
const bbb = @import("lib/aaa.zig");
```

zls sorts file imports by the binding name (`aaa`) unless the path contains a
`/`, in which case it sorts by the path (`lib/aaa.zig`). Under path sorting,
`lib/aaa.zig` comes before `zeta.zig`. Under zls's rule, `aaa` comes first.
This mixed key is the "random" part of zls's order.

**Pick: 3a / 3b / 3c / 3d**

### 4. What counts as an import, and what happens to aliases

**4a: only direct `@import` declarations move.**

```zig
// before
const mux = @import("mux.zig");
pub const Client = @import("client.zig").Client;
const connection = @import("connection.zig");

// after
const connection = @import("connection.zig");
pub const Client = @import("client.zig").Client;
const mux = @import("mux.zig");
```

Only `mux` and `connection` move. The member import `Client` stays where it is,
so it can sit in the middle of the block. Aliases like `const Io = std.Io;`
also stay put, even when they sit between imports. The direct imports are
sorted as a subsequence; everything else keeps its position. Section blank
lines get awkward when a non-import declaration sits between two sections.

**4b (recommended): direct and member imports move; aliases inside the top
block attach to their parent and sort by their fully resolved path. Aliases
below other code stay put.**

```zig
// before
const mux = @import("mux.zig");
pub const Client = @import("client.zig").Client;
const connection = @import("connection.zig");

// after
pub const Client = @import("client.zig").Client;
const connection = @import("connection.zig");
const mux = @import("mux.zig");
```

Aliases sort by their resolved path, so a namespace comes before the aliases
that drill into it:

```zig
const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
```

`mem` (`std.mem`) comes before `Allocator` (`std.mem.Allocator`). An alias
stays with its parent import:

```zig
const stdx = @import("stdx");
const net = stdx.net;
const testingx = @import("testingx");
```

`testing` at line 325 of `fixer.zig` does not get hoisted, because it is below
other declarations and outside the top block.

**4c: the full isort model (first pick; replaced by 4b after the stdx run).
Aliases are from-imports, sorted by the import path, then the member name.**

```zig
// before
const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const testing = std.testing;
const Allocator = std.mem.Allocator;

// after
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const print = std.debug.print;
const testing = std.testing;
```

This is the most ruff-like. It also reorders the std alias idiom in every file,
which is a lot of churn for a cosmetic gain.

**Pick: 4a / 4b / 4c**

### 5. Placement

**5a (recommended): one block at the top. Imports after other declarations are
reported and the fix moves them.**

```zig
// before
pub fn main() void {}

const mux = @import("mux.zig");

// after
const mux = @import("mux.zig");

pub fn main() void {}
```

This is what Go and Python require. It fixes
`http/src/h2/client/root.zig`, where one import at the bottom currently makes
zls move the whole block below the test.

**5b: rustfmt-style runs. Sort each contiguous run, leave placement alone.**

```zig
const std = @import("std");

pub fn main() void {}

const mux = @import("mux.zig");
```

Each run of one import is already sorted, so nothing changes. Imports scattered
through the file remain scattered.

**Pick: 5a / 5b**

### 6. Blank lines

**6a (recommended): one between sections, none inside, one after the block,
one after `//!`.**

```zig
//! HTTP/2 client adapters.

const std = @import("std");
const builtin = @import("builtin");

const cli = @import("cli");
const stdx = @import("stdx");

const Config = @import("Config.zig");

pub fn main() void {}
```

**6b: between sections only. Do not police the line after the block.**

Sections still get one blank line; the last import can sit flush against the
next declaration.

```zig
const Config = @import("Config.zig");
pub fn main() void {}
```

**6c: do not police blank lines at all. Only order matters.**

```zig
const std = @import("std");
const cli = @import("cli");
const Config = @import("Config.zig");
pub fn main() void {}
```

The section separator is universal. Ruff's `I001` also enforces
`lines-after-imports`, and the Zig idiom is one blank line before the first
declaration.

**Pick: 6a / 6b / 6c**

### 7. Default and configurability

**7a (recommended): fixed sections, on by default. A repo can disable it.**

```zig
// .ziglint.zon
.{
    .rules = .{
        .Z039 = .{ .enabled = false },
    },
}
```

The org sweep runs before the release, so the gate is green when it lands.

**7b: fixed sections, opt-in for one release. Enable it per repo first.**

```zig
// .ziglint.zon
.{
    .rules = .{
        .Z039 = .{ .enabled = true },
    },
}
```

This avoids flooding external users after an upgrade. The cost is one release
where the rule is not a gate unless a repo opts in.

**7c: configurable sections from day one, like gci and isort.**

Illustrative, not a committed API:

```zig
// .ziglint.zon, illustrative only
.{
    .rules = .{
        .Z039 = .{ .sections = .{ "std", "deps", "local", "files" } },
    },
}
```

Custom sections are real in large codebases, but the org does not need them
yet.

**Pick: 7a / 7b / 7c**

### 8. Scope of this change

**8a (recommended): Z039 check plus autofix only. CI and agents use `ziglint`
and `ziglint --fix`.**

This is the ruff model. The linter owns the order, the formatter stays out of
it, and there is one implementation.

**8b: also add `ziglint fmt --stdin` now, for editor save.**

That would look like this in Zed:

```json
{
  "languages": {
    "Zig": {
      "formatter": {
        "external": {
          "command": "ziglint",
          "arguments": ["fmt", "--stdin"]
        }
      },
      "format_on_save": "on"
    }
  }
}
```

The command does not exist yet. It would sort imports, then run the project's
`zig fmt`. This replaces zls's formatter for Zig. It is the end state if you
want organize-on-save, but it is new surface and a second thing to test.

**Pick: 8a / 8b**

## Public re-exports (decided 2026-12-13)

stdx has 238 top-level `pub const` declarations: 122 import-derived
re-exports, 51 public types, 47 other constants and aliases, and 7
conditionals. Grouping all of them would move public types and their methods
into an import block.

Biome `organizeImports` is the precedent: imports and exports are separate
chunks, imports first, exports after, one blank line between, and nothing
sorts across the boundary. `simple-import-sort` also exposes separate
`imports` and `exports` rules. Oxfmt's `sortImports` sorts imports only and
leaves exports alone, so it is not the grouping precedent.

The decision: a second block for **import-derived `pub const` re-exports only**
(direct imports, member imports, and aliases that resolve through them).
Private imports come first, then one blank line, then the public block. The
same sections and parent groups apply inside each block, with a blank line
between sections. Computed and conditional `pub const` declarations stay with
the code. A group comment preserves its group and the rest of the file still
sorts.

## Edge cases to test

These are settled by the choices above unless noted. They will be in the rule's
tests and doc examples.

- **Attached comments move with the declaration.** Both `//` and `///`:

  ```zig
  // standard library
  const std = @import("std");
  ```

  If `std` moves, the comment moves.

- **Trailing comments stay on the line:**

  ```zig
  const std = @import("std"); // the standard library
  ```

- **Freestanding comments are barriers.** A comment with a blank line before it
  does not move. The rule leaves the file alone rather than guess which side
  the comment belongs to.

- **Aliases inside the block attach to their parent** and sort by their fully
  resolved path. Aliases below other code stay where they are. This is 4b.

- **Member imports sort by their base path.**
  `pub const Client = @import("client.zig").Client;` sorts as `client.zig`.

- **`pub const` imports are imports.** Same rules as `const`.

- **Imports after code move to the top** under 5a.

- **Multiline declarations move as a unit.** The fixer re-renders, so the
  formatting normalizes.

- **`zig fmt: off`** regions are respected. If the import block overlaps one,
  the rule does not fire at all.

- **`ziglint-ignore`** suppresses the diagnostic on the first import line.

- **Duplicate and unused imports stay separate.** Z007 and Z013 still report and
  fix them. The fixer runs passes, so the order fix and the deletion fixes
  converge.

- **Parse errors:** no Z039, same as other rules.

- **CRLF:** the fixer already skips files with CRLF, so no fix.

- **Idempotence:** running `ziglint --fix` twice must produce the same bytes.
  The output must pass `zig fmt --check`.

## Answer table

Reply with a list like `1: 1a, 2: 2a, ...`. Anything left blank I take as the
recommendation. Decision 3 was entered as 3d and confirmed as 3a; 3d is
zls's mixed binding-name key. Decision 4 started as 4c and moved to 4b after
the stdx run showed aliases scattered across parents. Decision 9 uses the
Biome-style public block.

| #   | Decision               | Options                          | Recommended    | Your pick      |
| --- | ---------------------- | -------------------------------- | -------------- | -------------- |
| 1   | Sections               | 1a / 1b / 1c                     | 1a             | 1a             |
| 2   | Compiler section order | 2a / 2b                          | 2a             | 2a             |
| 3   | Sort key               | 3a / 3b / 3c / 3d                | 3a             | 3a             |
| 4   | What counts, aliases   | 4a / 4b / 4c                     | 4b             | 4b             |
| 5   | Placement              | 5a / 5b                          | 5a             | 5a             |
| 6   | Blank lines            | 6a / 6b / 6c                     | 6a             | 6a             |
| 7   | Default                | 7a / 7b / 7c                     | 7a             | 7a             |
| 8   | Scope                  | 8a / 8b                          | 8a             | 8b             |
| 9   | Public re-exports      | import-derived / all `pub const` | import-derived | import-derived |
