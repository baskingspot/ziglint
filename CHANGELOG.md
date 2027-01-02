# Changelog

Changes a user of ziglint notices, newest first, in the
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) form.

## [Unreleased]

### Fixed

- Method alias lookup and type-reference resolution follow long alias chains
  without fixed depth caps. A type behind more than 64 aliases no longer
  triggers a false Z027, and a function behind more than 8 local aliases still
  resolves.
- The language server applies unsaved editor buffers to the module graph
  before resolving types, so an edited file no longer resolves against stale
  disk node positions.
- Z035 no longer suggests an alias when any prefix of the qualified path
  resolves to a `var`; later writes would make the alias hold a stale snapshot.
  For an unresolved import, a file-wide write to the aliased path or a prefix
  also suppresses the alias.
- An invalid `.ziglint.zon` fails the run with a diagnostic naming the file and
  location instead of falling back to default rules. A missing file still
  selects the default config.
- The experimental Zed extension builds for `wasm32-wasip2`, so Zed remote
  hosts can load `extension.wasm` instead of rejecting it as a core module.

## [0.15.0] - 2027-01-01

### Added

- Z045 reports `comptime` on an expression that is already evaluated at
  compile time, such as a comptime parameter, a builtin result, or the body of
  a function that returns `type`. The fix removes the keyword.

### Changed

- Z018 also reports casts in enum tag values where the backing type already
  supplies the type, including `@as(u32, @intCast(c.T_Foo))` and a bare
  `@intCast(c.T_Foo)`. The fix removes the redundant wrappers.
- Type resolution is much faster. Linting a 300,000-line project on macOS takes
  less than a tenth of the time.
- Linting a large tree is faster across the board: line starts, declarations,
  and method lookups are indexed or cached, and the CLI reuses each module's
  parsed tree. Linting `bs` (322,000 lines) drops from 11.8 s to 0.53 s of CPU
  time, with identical diagnostics.

## [0.14.0] - 2026-12-30

### Added

- Z044 prefers a one-level namespace alias for a repeated `std` path when
  uses pay for the declaration. It counts token and node savings for paths
  such as `std.mem` and suggests `const mem = std.mem;` at five uses; it never
  suggests deeper aliases such as `std.mem.eql` or paths from other imports.
  The module list defaults to `std` and is configurable with `.Z044 = .{
  .modules = .{ "std", "stdx" } }`. The rule is on by default.
- Z042 is an opt-in rule that requires `Allocator` parameters and struct
  fields to be named by contract: `gpa` for general-purpose or individual
  frees, or `arena` for arena-backed lifetimes. It flags the generic names
  `allocator` and `alloc` and is disabled by default. Enable it with
  `.Z042 = .{ .enabled = true }` in `.ziglint.zon`.
- `ziglint --format=json` prints one JSON object per finding on stdout with
  `code`, `path`, `line`, `column`, and `message` keys. These five keys are
  the stable shape: new keys can arrive in a minor release, and renames or
  removals wait for a major release. A clean run prints nothing and exits 0;
  findings or an unreadable input exit 1. Errors and `--verbose` output stay
  on stderr.
- Z043 prefers returning the whole switch or if when every branch returns.
  It reports statement-level constructs and fixes them to one return expression.
- Z041 reports the deprecated capitalized optimize mode names in `.zig` and
  `.zon` code, comments, and string literals. Code uses the resolved optimize
  type, so another enum's `.Debug` or `.ReleaseFast` does not report. The rule
  is on by default and recommends `debug`, `safe`, `fast`, and `small`.
- ziglint is a Zig module. `@import("ziglint").lint` runs the rules on the
  files you give it and returns the diagnostics, with their fixes. It does not
  print or read `.ziglint.zon`.

### Changed

- Z025 also reports a `catch` that returns each matched error unchanged, including a block with only that return and a handler that branches on the error and returns it in every arm. The fix rewrites it to `try` where the operand allows the rewrite.
- Z029 and Z038 find more cases: calls through a local value, and values inside `if`, `switch`, `orelse`, struct fields, and array elements. A static `Type.function()` call no longer skips its first parameter.
- Z020 names the innermost struct that contains `@This()`.
- Z026 allows an empty `catch` inside a `switch` under `defer` or `errdefer`.
- Files in the standard library that import `std.zig` resolve it as `std`. This changes results for several rules when you lint the standard library itself.
- `--verbose` prints one module graph time per directory, and no longer prints
  a type resolver time.

### Fixed

- Self-referential declarations such as `const testing = testing;` no
  longer crash the type resolver. The declaration is skipped.
- Z011 reports deprecated const and type references, not only calls.
  `std.debug.runtime_safety` in an initializer or condition now reports. The
  compiler `@import("builtin")` module is no longer mistaken for the
  deprecated `std.builtin` alias.
- Z038 resolves std re-export aliases such as `const Io = std.Io;`.
  `const t = Io.Timestamp.now(io, .awake)` now reports and fixes to
  `const t: Io.Timestamp = .now(io, .awake)`.

## [0.13.2] - 2026-12-25

### Fixed

- ziglint no longer crashes when a function's return type makes it load
  another file at the wrong moment. Linting its own source did so on macOS.

## [0.13.1] - 2026-12-24

### Fixed

- Doc tests run each example in its own directory, so case-insensitive
  filesystems no longer reuse `config.zig` for a later `Config.zig` example.

## [0.13.0] - 2026-12-22

### Added

- Z040 reports a PascalCase file that has no top-level fields, the inverse of
  Z009. A file with top-level fields is a type and takes a PascalCase name. A
  file without them is a namespace and takes a lowercase name. The rule is on
  by default, so existing trees can report new findings.

### Fixed

- Directory walks skip `zig-pkg/`, as they already skip `zig-cache/` and
  `zig-out/`. Fetched package dependencies are no longer linted or formatted
  unless passed directly.
- Z009, Z021, and Z040 count an aligned top-level field such as
  `foo: u32 align(4),` as a file-as-struct field.
- Z010 covers type-qualified decl literals when the expected type is the
  receiver type: `var rtt: Rtt = Rtt.init` and `return Rtt.init` report and fix
  to `.init`. Annotated declarations also report explicit struct init such as
  `const point: Point = Point{ .x = 1 }`.
- Z038 reports method calls in declarations that already have a type
  annotation, such as `var point: Point = Point.init(1, 2)`, and fixes to
  `var point: Point = .init(1, 2)` without adding a second annotation.

## [0.12.0] - 2026-12-21

### Added

- Z038 covers assignments, returns, and struct-literal fields when the target
  type is the called type: `self.point = try Point.parse(text)`,
  `return try Point.parse(text)`, and `.point = try Point.parse(text)` become
  anonymous calls. The resolver now resolves local variables, parameters,
  fields, optional and error-union targets, and std method return types.
- Package imports resolve from `build.zig` modules and `build.zig.zon`
  dependencies in `zig-pkg/` or the Zig package cache, so types imported from
  another baskingspot package participate in semantic rules.
- Z038 covers generic constructors: `Map(u16).init(...)`,
  `std.StaticStringMap(T).initComptime(...)`, and aliases to an instantiation
  (`const X = Map(u16); X.init(...)`) report and fix to
  `const x: X = .init(...)`. The resolver follows a type function to the
  container it returns, loads std modules on demand, and resolves a local type
  alias by its enclosing declaration. `Self` and `@This()` now resolve through
  named error unions (`Error!Self`) and optionals.
- Z038 covers fallible constructors: `const x = try T.init(...)` reports when
  the error union's payload is `T`, and `ziglint --fix` writes
  `const x: T = try .init(...)`. `Self` and `@This()` return types resolve to
  their container. A call wrapped in `catch` or `orelse` gets no result type
  from the declaration, so it is left alone.

### Fixed

- `ziglint --fix` runs the semantic rules, so a diagnostic that needs the type
  resolver, such as Z038, now carries its edits.
- The module graph follows member imports (`@import("x.zig").X`), so linting
  a file on its own resolves the same declarations as linting its directory.

## [0.11.1] - 2026-12-14

### Fixed

- Z039 keeps a top-level declaration that appears before the import block
  below it. Import aliases move with the block, so a file-as-struct
  `const Name = @This();` no longer splits the imports.

## [0.11.0] - 2026-12-14

### Added

- Experimental `ziglint lsp`: a language server over stdio for editors. It
  publishes ziglint diagnostics, quick fixes, fix-all, and organize imports,
  and runs beside zls. The Zed extension source is in `editors/zed`.

## [0.10.2] - 2026-12-14

### Fixed

- Z037 treats a `pub inline fn` as public. It no longer reports a public inline
  function as an unused private declaration.
- Z010 only suggests anonymous enum syntax for enum values. A struct namespace
  that holds integer constants keeps the explicit path.

## [0.10.1] - 2026-12-14

### Fixed

- Z035 no longer reports the left side of an assignment, or an alias of a
  runtime value, as a qualified path to replace. `node.entry.value = value`
  with `const old = node.entry.value`, and a later `list.items.len` with
  `const start_len = list.items.len`, were reported as "use alias", which
  would have changed the program. Only alias chains rooted at an import
  participate now.

## [0.10.0] - 2026-12-14

### Changed

- **Breaking:** Z039 is on by default. A tree upgrading to 0.10 reports
  unsorted import blocks until it runs `ziglint --fix` or `ziglint fmt`. The
  first run can be a large diff: the order now has a private block, a public
  re-export block, parent groups for aliases, and no blank lines inside a
  section. The rule note has the layout and examples.
- **Breaking:** building from source now needs Zig 0.17. The released binaries
  are static, and ziglint parses the source it is given, so a tree on an older
  release still lints. The standard library that the deprecation checks read is
  the one that ships with the toolchain; `--zig-lib-path` points it at another.
- `ziglint fmt` uses the paths in `.ziglint.zon` by default; Z039 applies only
  there. Explicit paths are layout-only for files outside the lint set. The 1.0
  config will split the lint and format scopes
  ([#45](https://github.com/baskingspot/ziglint/issues/45)).

### Added

- Z039 keeps import-derived declarations in two blocks at the top of the file:
  private imports, then public re-exports, with compiler/std, modules, and
  files sections in each. Direct and member imports are parents; their aliases
  follow, sorted by resolved path. `ziglint --fix` rewrites the blocks; Z007
  and Z013 still own duplicates and unused imports.
- `ziglint fmt` formats paths or the configured paths: it applies Z039 only,
  then runs the project's `zig fmt` over `.zig` and `.zon`. `--check` lists the
  files that would change; `--stdin` is the editor form. It replaces the direct
  `zig fmt` call in a repo's `just fmt` and `just lint`.
- Z038 reports `const x = T.method(...)` when the method returns `T`; write
  `const x: T = .method(...)`. A method that returns another type, a call on a
  value, and a fallible constructor are left alone.
- Z037 reports unreferenced container-scoped constants, variables, and functions.
  Public, exported, and test declarations are excluded.
- `--name=value` works for every option, and short options cluster: `-vv`,
  `-h`. The same cursor handles `--`, so a path that starts with a dash is a
  path.

### Fixed

- Z023 allows a format string after the allocator, as in
  `ArrayList.print(self, gpa, comptime fmt, args)`. `comptime T: type` there is still flagged.
- An input the command cannot examine makes it exit with status 1: a missing
  path, a file it cannot read, or a directory it cannot open or walk. It used
  to report success for all four.
- Z034, Z035, and Z036 resolve aliases through enclosing blocks and containers.
  Local aliases work, and shadowed names no longer resolve to file-scope declarations.
- An eighth argument hid the rest: the parent map held eight children per node,
  so the ninth argument of a call had no parent and was never walked. The same
  cap hid a local alias declared after the eighth statement in a block, which
  silenced Z011, Z034, and Z035 there.

## [0.9.0] - 2026-11-24

### Added

- `ziglint --explain Z024` prints what a rule does, what it saw, and how to fix
  it, without leaving the terminal. `ziglint --list-rules` prints the index, so a
  code in a finding is one command away from its note.
- `--explain RULE` prints the rule's note, with the settings your `.ziglint.zon`
  overrides first: `max_length: 80 (default: 120)`.
- `--list-rules` prints every code and title, and marks the rules that are off
  by default.

### Changed

- A rule without a note no longer compiles, and the doc tests run every note's
  examples in enum order. A gap cannot ship.

## [0.8.3] - 2026-11-13

### Fixed

- 0.8.2 taught Z011 to resolve a method receiver that is a function parameter,
  which is what `b.lazyDependency(...)` in a `build.zig` needs. It did not
  cover the shape those calls usually take:

  ```zig
  const testingx_dep = b.lazyDependency("testingx", .{ .target = target }) orelse
      return;
  ```

  The receiver resolved to nothing, so the call went unreported.

- **Parent map (missing edges)**: the map that connects a node to its parent
  covered only a subset of node tags. `orelse` and every binary operator were
  missing, so a walk from a use site to its enclosing function stopped at
  them. The map now covers `orelse`, the arithmetic, bitwise, boolean, and
  shift operators, array access and concatenation, slice expressions, and
  error unions. A call in any of those positions can reach its enclosing
  function again.

  Rules that visit a node to check it now also reach expressions in those
  positions. Against the Zig 0.16 tree this surfaces 27 findings that were
  invisible before (Z004, Z010, Z016, Z017, Z020, Z029) and corrects the type
  name in 3 Z020 messages. Every one was checked: they are calls and
  assertions written inside `orelse` blocks and binary expressions, not
  false positives.

- `b.lazyDependency(...) orelse return` is reported; a plain
  `const x = b.lazyDependency(...)` was already reported in 0.8.2.
- New tests cover a deprecated method behind `orelse` and behind a boolean
  operator; both fail without the parent-map fix.
- Whole-tree diff against 0.8.2: `+27` diagnostics, all confirmed above,
  and no rule's output disappears.

## [0.8.2] - 2026-11-13

### Fixed

- This release fixes a class of Z012 false positives on type aliases, the
  false negatives that hid behind them on qualified paths, and the Z011 gap
  that kept `b.lazyDependency(...)` in a `build.zig` from being reported.

- **Z012 (aliases are transparent)**: `pub const Code = u40` was reported as
  a private type. The builtin table listed only the common integer widths, so
  `u40` did not count as a primitive and `Code` was never recorded as a type
  declaration. Any alias that reduces to a type the caller can spell is no
  longer reported, whatever its `pub` status: a primitive, another pub type,
  or a shape like `[]const u8` around one. `pub const UINT = c_uint` was the
  same bug, and the C ABI primitives were missing from the table as well.
- **Z012 (local types read as imports)**: a resolver answer of `user_type`
  counted as an import even when the type lived in the same module. That
  excused every local alias to a private type: `const Alias = Hidden;` with a
  private `Hidden` went unreported, as did `const ObjectPointer = *anyopaque`.
- **Z012 (qualified paths)**: `Outer.Inner` in a signature was never checked,
  and an alias whose initializer is a qualified path read as an import. Both
  are checked now: the base must be nameable by the caller and the field must
  be `pub` in its container. Against the Zig 0.16 tree this finds 13 published
  functions that hand out a private nested type, plus one private nested error
  set reported as Z015.
- **Z011 (parameter receivers)**: `fn build(b: *std.Build)` receivers resolved
  to unknown, because the resolver only knew module-level declarations, and
  pointer types resolved with no pointee, so method lookup on `b` or `self`
  found nothing. The resolver now resolves pointer and optional children and
  unwraps them for method lookup, and the linter maps a parameter receiver to
  its declared type. This finds 3 deprecated calls in the Zig 0.16 tree,
  including `std.Build.Cache.addFile` called through `self`.
- **Z011 (multi-line messages)**: a deprecation doc that runs to several lines
  (`std.mem.Allocator.dupeZ`) produced a diagnostic that continued on the next
  output line. The message now carries the deprecation line only.
- **Duplicate diagnostics**: a signature that names the same private type
  twice (`f(a: Hidden, b: Hidden)`) reported the function twice.
- One diagnostic per report site is now enforced, and the Z012 and Z011 changes
  were diffed against the whole Zig 0.16 tree before release: 17 new reports,
  all confirmed as genuine findings, and 2 Z012 false positives removed. No
  other rule's output changed.

## [0.8.1] - 2026-11-07

### Fixed

- ziglint 0.8.0 could segfault, or report the wrong thing, on a call to a method
  of a stdlib type that is declared inside a module std.zig imports, such as
  `std.zig.Color.settingFromEnvironment(...)` or
  `std.zig.EnvVar.ZIG_LOCAL_CACHE_DIR.get(...)`. Whether it crashed depended on
  memory layout, so the same tree could pass on one run and crash on the next,
  and passing `--zig-lib-path` only moved the crash around.

- **Resolver (use-after-free)**: the stdlib lookup follows imports through
  paths it owns and frees them when it returns. For a type declared inside an
  imported module, the method's definition kept pointing at that freed path.
  The arena reuses those bytes at once, so Z011, Z029, and the other checks
  that resolve a called function could look the definition up in a different
  module (on Zig 0.17, `std.zig` instead of `zig.zig`) and read past that
  module's node array. The definition now names its module through the module
  graph's own copy of the path.

## [0.8.0] - 2026-10-30

### Added

#### Z035: Use an alias instead of the qualified path

When a file declares a top-level alias such as `const testing = std.testing;`,
Z035 reports calls that spell the qualified path instead:

```
Z035: test.zig:9: use alias 'testing' instead of 'std.testing'
```

The declaration itself is never reported. This catches the file where one test
uses `testing.expect(...)` and a newly added test uses `std.testing.expect(...)`.
Aliases of namespaces, types, functions, and values are matched by path.
Nested aliases report the longest match once.

A use is skipped when it is an argument to a call, or an operand of `==` or
`!=`, that also names the alias elsewhere in the expression. This keeps tests
such as `expectEqual(alias, path)` from receiving a suggestion that would make
the comparison vacuous.

Known limitations: only top-level aliases initialized directly from a path are
tracked, and path text is compared without resolving shadowed names.

Z035 is enabled by default. Running it over the Zig standard library produces
1,630 findings; running over the baskingspot repositories produced 124 findings
in 34 files.

## [0.7.1] - 2026-10-25

### Fixed

- Z011 reported deprecated calls reached by the recursive AST walk, but that walk
  stops at function signatures, container fields, and type wrappers. A
  `std.meta.Int()` call in a return type or struct field passed without a
  warning, while the same call in a function body was reported.

- **Z011 (type positions)**: the rule now sweeps the node table for call
  nodes, so every call is checked exactly once regardless of position. This
  covers function return types, parameter types, struct fields, optional,
  pointer, and array wrappers, return expressions, switch prongs, and
  array/struct initializers.
- **Z011 (stdlib aliases)**: `const copy = std.mem.copyBackwards;
  copy(...)` is reported. Local aliases between functions were already
  followed; aliases whose target lives in the stdlib were not.
- **Z011 (Zig 0.16 `std.meta`)**: `std.meta.Int` (use `@Int`) and
  `std.meta.Tuple` (use `@Tuple`) are the two deprecated constructors in the
  0.16 standard library. Both are now detected in every position.

The wider sweep found 21 calls to the deprecated `std.mem.indexOf`,
`indexOfScalar`, and `indexOfPos` aliases in ziglint itself, hidden under
`orelse` and `or` expressions. They now use `find`, `findScalar`, and
`findPos`.

## [0.7.0] - 2026-10-20

### Added

- This release adds Z034 and fixes Z011 so that deprecations on whole stdlib
  modules are detected, not just deprecations on the called declaration.

#### Z034: Use `writeAll` for literal prints on `Io.Writer`

`writer.print("literal", .{})` performs no formatting. With an empty args
tuple, `print` walks the literal and calls `writeAll` on it anyway. The empty
tuple exists only because `print` requires it, and the call reads as if
interpolation was intended. Z034 recommends `writeAll` instead.

The receiver must resolve to `std.Io.Writer`. Unresolved receivers are
skipped because `std.debug.print` and `std.json.Stringify.print` have the
same call shape but no `writeAll` alternative. Function parameters,
explicitly typed locals, top-level declarations, and fields of same-file
types are checked. Alias chains such as `const Io = std.Io;` and
`const Writer = std.Io.Writer;` resolve.

### Fixed

#### Z011: Detect deprecated stdlib modules

A module deprecation is documented on the module declaration, not on each
function it contains. `std.fs.path` is deprecated in Zig 0.16, but its
functions are not, so `std.fs.path.basename(path)` passed without a warning.
Z011 now walks up the receiver's module chain and reports the deprecated
namespace:

```
Z011: main.zig:3: 'std.fs.path' is deprecated: Deprecated, use `std.Io.Dir.path`.
```

The marker parser also accepts the `Deprecated, use ...` comma form used by
128 doc comments in the Zig 0.16 standard library. Previously only
`Deprecated:`, `Deprecated;`, and `Deprecated in favor of` were recognized.

ziglint's own `std.fs.path` calls moved to `std.Io.Dir.path`.

## [0.6.2] - 2026-10-13

### Fixed

- Z006 flagged every PascalCase alias built with a 0.16 type-constructor builtin
  (`@Int`, `@Pointer`, `@Struct`, `@Enum`, `@Union`, `@Tuple`, `@Fn`,
  `@FieldType`, `@EnumLiteral`). The builtin recognition list predated 0.16:
  `@Type` was removed and replaced by these fine-grained constructors, and the
  list was never updated for its replacements. Against the 0.16 standard
  library, this release removes 24 Z006 false positives (5970 → 5946 reports)
  and adds none.

- **Z006 (missing type-constructor builtins)**: the type-returning builtin
  list recognized 7 of 14 builtins. It existed in three stale copies — the
  Linter type-expression check, the resolver builtin-call handling, and the
  resolver builtin type-ref check. All three now read one shared list:
  `TypeResolver.isTypeReturningBuiltin`.
- **Resolver (multi-argument builtin calls)**: only 0-2 argument builtin
  calls reached the resolver builtin handling. Constructors like `@Struct`
  take 4-5 arguments, so they resolved as unknown in module-graph mode.
- **Z006 (`@typeInfo` misclassified)**: the resolver treated `@typeInfo` as
  returning a type. It returns a `std.builtin.Type` value, so PascalCase
  bindings like `const Info = @typeInfo(x);` were silently allowed. They are
  flagged now.

## [0.6.1] - 2026-10-07

### Fixed

- 0.6.0's resolver work introduced two stacked bugs that made Z012 flag
  every `const X = @import("...").X;` file-local alias to a type that is
  pub at its definition — up to 115 false positives in a single project
  migration. Both are fixed and covered by regression tests.

- **Z012 (bare module imports)**: `isImportedType` treated an unresolved
  resolver answer as an authoritative "not imported" and never reached its
  own syntactic fallback. Build-declared module names (`@import("runtime")`)
  resolve to nothing in the module graph — the syntactic fallback now runs
  for anything the resolver cannot answer.
- **Z012 (member-of-module access)**: `@import("x.zig").Action` answered
  unknown even when `x.zig` was in the module graph — the 0.6.0
  module-root fn search covered method calls (`mod.someFn()`) but not plain
  member access. A module receiver now resolves its member through the
  module's root declarations.

## [0.6.0] - 2026-10-07

### Fixed

- This release clears the false-positive families that forced `ziglint-ignore`
  comments across real codebases. Five rule families were misfiring on
  idiomatic Zig; each fix was driven by a live corpus of ignores and is
  covered by regression tests.

- **Z028**: `const log = @import("log.zig").scoped(.mod);` — chained calls on
  imports are allowed when the result lands in a top-level const. The
  `std.log.scoped` idiom with a project-local module no longer flags.
- **Z015**: composed error sets (`pub const E = A || B || error{...}`) are
  recognized as public type declarations. Every pub function returning one
  was previously flagged as exposing a private error set.
- **Z006**: type aliases built with any type-returning builtin — `@Vector`,
  `@Frame`, `@Struct`, `@Fn`, `@This`, `@TypeOf` — are recognized by a single
  shared list. `const Chunk = @Vector(N, u8)` no longer flags as a camelCase
  variable.
- **Z012**: the private-type check now searches every enclosing container
  (methods of `Connection.Io` referencing types pub in `Connection`), exempts
  container-self references (`fn bar(self: *Foo)`) and `Self = @This()`
  aliases, and understands `union(enum)` containers.
- **Z012 (new coverage)**: pointer, slice, and array signatures are now
  traversed, so `pub fn take(h: *Hidden)` — previously invisible — is
  checked like any other exposure.
- **Z006/Z012 (semantic mode)**: with the module graph, camelCase
  type-functions (std.log-parity `scoped`/`withContext`) resolve through the
  TypeResolver instead of name-shape heuristics. Two resolver bugs fixed on
  the way: `@import("x.zig")` was typed with the importing module's path,
  and module-root functions were unsearchable.
- **Z023 (semantics change)**: the rule now orders structural parameters
  only — `comptime T: type`, then comptime values, then `Allocator`, then
  `Io`. Runtime value parameters are position-free, so writer-first APIs
  (`std.fmt.format(writer, comptime fmt, args)`) and ctx-then-callback
  registrations no longer flag.
- **Crash fix**: container member lookups returned a dangling slice into a
  dead stack frame; only some stack layouts (CI) read garbage and crashed.
  Callers now own the buffer.
- **Z026 docs**: the preferred fix for best-effort stdio catches is now
  documented — a `std.debug.print`-style void wrapper that swallows the
  error once, so call sites never need a catch.

### Changed

- Breaking changes: None in the library API. Diagnostic output changes in both
  directions: Z023 is relaxed (fewer diagnostics), and Z012 pointer traversal
  means genuine exposures through `*T`, `[]T`, and `[N]T` now newly flag.

## [0.5.3] - 2026-07-20

### Changed

- This release focuses on making ziglint diagnostics safe to follow. Suggested
  changes now better preserve Zig semantics, avoid false positives, and provide
  enough context to produce compiling fixes.

- Z017 now consistently flags `return try expression` and recommends hoisting
  `try` into a local. This preserves payload coercions such as `!Thing` to
  `!?Thing` that can break when `try` is simply removed.
- Z002 now recommends valid discard assignments (`_ = expression;`) or a
  normally named binding instead of misleading underscore declarations.
- Z003 includes the parser's actual error and precise source offset.
- Z004 uses the declaration's real type and tells users to preserve declaration
  kind, modifiers, and initializer fields.
- Z010 only removes explicit struct initializer types when a resolved concrete
  parameter expects that same type. Generic and unresolved calls are left
  unchanged.
- Z016 only rewrites verified `std.debug.assert` calls, avoiding duplicated side
  effects in project-defined `assert` functions.
- Z020 recommends the enclosing type name in named structs and `Self` in
  anonymous structs.
- Z023 consistently places all comptime parameters before `Allocator`, `Io`, and
  ordinary runtime parameters.
- Z028 allows `_ = @import(...)` only in test blocks.
- Z030 uses the actual deinit receiver name and accepts early-return branches
  that explicitly invalidate it.
- Z033 now applies its vague-name policy only to type names, not ordinary
  functions such as `processData`.
- Additional corrections clarify deprecation markers, private error-set API
  impact, accepted `@This()` aliases, and Z024's byte-based line-length limit.
- Documentation examples can now include compiler probes. Important suggested
  rewrites are checked with `zig test` as well as ziglint, including the nullable
  error-union coercion that motivated the Z017 change.

## [0.5.2] - 2026-02-08

### Changed

#### Module graph construction is now 3000x faster! 🚀

Dramatically improved module graph build performance through two key optimizations:

**Before:** ~1850ms to analyze `build.zig` (loading 308 modules from std with ZIR)
**After:** ~0.6ms to analyze `build.zig` (loading 2 modules without ZIR)

**What changed:**

1. **Disabled ZIR generation** - ZIR was added proactively in v0.4.0 for future control flow analysis (issue #18), but no rules currently use it. Generating ZIR took 10-50ms per module.

2. **Skip recursing into std library** - When linting user code like `build.zig`, we don't need to parse all 300+ modules from the standard library. Now we only load the root `std.zig` file.

**Impact on real-world usage:**

```bash
# Linting a single file that imports std
Before: ~2 seconds
After:  ~0.4 seconds (5x faster)

# Linting entire src/ directory
Before: Previously slow on large projects
After:  Dramatically faster startup and analysis
```

These optimizations can be easily reverted if control flow analysis is implemented in the future (see well-documented code comments in `src/ModuleGraph.zig`).

- ZIR generation infrastructure remains in place and can be re-enabled by uncommenting documented code sections
- Module graph now loads only user code + top-level std.zig instead of recursively parsing the entire standard library
- All tests pass; linter functionality unchanged
- Verified against GitHub history: ZIR added in commit 14bbe87 but never used by any rules

## [0.5.1] - 2026-02-08

### Fixed

#### Z011: Fixed deprecation detection in nested contexts

Previously, ziglint failed to detect deprecated function calls inside `try` expressions, `catch` blocks, and other nested AST contexts. This was due to incomplete AST traversal in the linter.

**Fixed detection for:**

- `std.meta.intToEnum()` - deprecated in favor of `@enumFromInt()`
- `std.meta.TagPayloadByName()` - deprecated in favor of `TagPayload` with `@field()`
- `std.enums.nameCast()` - deprecated in favor of `@enumFromInt(@intFromEnum())`
- `std.unicode.utf8Decode()` - deprecated in favor of `utf8DecodeAssumeValid()`
- And many other deprecated functions that were previously missed

**Technical details:**

- Fixed `visitChildren()` to recursively visit all child nodes for unhandled AST node types
- Now catches deprecations in try expressions, catch blocks, and other complex contexts
- Added test corpus to prevent regressions

**Example - now detects:**

```zig
pub fn main() !void {
    // Previously missed, now detected:
    _ = try std.meta.intToEnum(MyEnum, 1);
}
```

#### Code Quality

- Fixed Z011 violation in ziglint's own codebase: replaced deprecated `std.mem.trimLeft` with `std.mem.trimStart`
- Fixed Z007 violations: eliminated 20 duplicate `ModuleGraph` imports across test functions
- Added test cases for deprecated functions we don't yet detect (marked as skipped for future work)
- Detection still requires improvement for:
  - Deprecated methods on local variables (requires flow analysis)
  - Deprecated const values that aren't function calls

### Added

- Added `--verbose` flag with timing information for performance analysis
- Added per-rule timing breakdown to verbose output
- Improved verbose output with colors and rule summary
- Better directory linting with verbose logging

## [0.5.0] - 2026-02-01

### Added

Three new naming convention rules based on the official Zig Style Guide:

- **Z031**: Avoid underscore prefix in identifiers - detects `_like_this` naming pattern
- **Z032**: Acronyms should use standard casing - detects `XMLParser` (should be `XmlParser`)
- **Z033**: Avoid redundant words in identifiers - detects "Value", "Data", "Context", "Manager", "State", "utils", "misc" (disabled by default)
- Z033 is disabled by default as it can be controversial. Enable it in `.ziglint.zon`:

  ```zig
  .{
      .rules = .{
          .Z033 = .{ .enabled = true },
      },
  }
  ```

## [0.4.1] - 2026-01-31

### Fixed

- **Z020**: No longer flags `@This()` when passed as a function argument (e.g., `testing.refAllDecls(@This())`)

## [0.4.0] - 2026-01-31

### Added

- **Z028**: Inline `@import` should be assigned to a top-level `const`
- **Z030**: `deinit` functions should set `self.* = undefined`

### Fixed

- **Z012**: No longer flags pub types within the same enclosing struct as private
- **Z006**: Allows camelCase function aliases (e.g., `const foo = @import("std").debug.print`)
- Fixed directory traversal on Windows

## [0.3.0] - 2026-01-30

### Added

#### New Lint Rules

- **Z023**: Argument order lint rule - flags comptime value params that should come before runtime params
- **Z024**: Line length lint rule with config file support (`zlint.json`)
- **Z025**: No-catch-return rule - detects `catch return` patterns
- **Z026**: Suppressed-errors rule - flags error suppression patterns
- **Z027**: Flag instance access to container-level decls
- **Z029**: Detect redundant `@as` in result-location contexts

#### Improvements

- Z006: Recognize more type expressions as type aliases including primitive types and PascalCase labeled blocks
- Z011: Improved deprecated stdlib function detection
- TypeResolver: Add type-vs-instance resolution and function call return type resolution
- `--help` and `--version` now exit with code 0

#### Documentation

- Added comprehensive documentation for all linter rules in `docs/rules/`
- Added executable documentation tests for linter rules
- Added nix devShell for development

#### Build

- Added `aarch64-linux` build target to CI and releases

## [0.2.2] - 2026-01-25

### Changed

- Z006: recognize primitive types as valid type aliases

### Fixed

- Fix Z019 false positive for local structs in large functions
- Fix Z019 false positive for structs in if/while/for bodies

## [0.2.1] - 2026-01-24

### Changed

- Build system now caches the lint step properly, skipping re-runs when source files are unchanged
- Diagnostics output to stderr for proper build system integration

## [0.2.0] - 2026-01-24

### Added

- **Z017**: Flag redundant `try` in return statements (`return try expr` → `return expr`)
- **Z018**: Flag redundant `@as` when type is already known from context
- **Z019**: `@This()` in named struct; use the type name instead
- **Z020**: Inline `@This()`; assign to a constant first
- **Z021**: File-struct `@This()` alias should match filename
- **Z022**: `@This()` alias in anonymous/local struct should be `Self`

### Changed

- Z006: Treat error set merges as type aliases
- TypeResolver: Support aliased std imports
- Fix Z017 message dim color leak
- Fix addLint caching by using LazyPath

### Removed

- Z008: Comment divider line rule (removed)

## [0.1.0] - 2026-01-22

### Added

- Initial release of ziglint
- Zig linting and style checks
- Cross-platform support (macOS, Linux, Windows)
