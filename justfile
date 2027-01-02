# ziglint: opinionated linting, in 43 rules. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests. `zig build test` also runs zig fmt and ziglint on this source. Arguments pass to the test runner: `just test --filter=Z024` or `just test --slowest=10`")]
[group("test")]
test *ARGS:
    zig build test --summary all -- {{ ARGS }}

[doc("Unit tests (safe). The doc tests run the linter in both modes: lazy analysis hides code that only instantiates in one")]
[group("test")]
test-safe:
    zig build test -Doptimize=safe --summary all

[doc("The gate: the debug and safe suites")]
[group("ci")]
check: test test-safe

[doc("Build the experimental Zed extension WASM. Uses a temporary rustup toolchain and the wasm32-wasip2 target; network access is required")]
[group("editors")]
zed-build:
    #!/usr/bin/env bash
    set -euo pipefail
    rustup_home="${TMPDIR:-/tmp}/ziglint-rustup"
    cargo_home="${TMPDIR:-/tmp}/ziglint-cargo"
    nix shell nixpkgs#rustup -c env RUSTUP_HOME="$rustup_home" CARGO_HOME="$cargo_home" sh -c '
        set -euo pipefail
        rustup toolchain install stable --profile minimal --target wasm32-wasip2
        cd editors/zed
        rustup run stable cargo build --release --target wasm32-wasip2
        cp target/wasm32-wasip2/release/ziglint_zed.wasm extension.wasm
    '

[doc("Smoke-test the language server over stdio: initialize, diagnostics, code actions, .zon and scope filters, shutdown")]
[group("test")]
lsp-smoke:
    zig build -Doptimize=fast
    python3 tools/lsp_smoke.py zig-out/bin/ziglint

[doc("Run this tree's ziglint. Arguments pass through: `just ziglint --explain Z024`, `just ziglint src`")]
[group("dev")]
ziglint *ARGS:
    zig build run -- {{ ARGS }}

[doc("Diff all rules on the installed std and local repos against main: `just diff-rules ../cli ../stdx` or `just diff-rules --base origin/main ../cli`")]
[group("dev")]
[positional-arguments]
diff-rules +REPOS:
    @python3 tools/diff_rules.py "$@"

[doc("Build the Nix package in the sandbox with no network, and print its version. A Nix build has no .git, so the version comes from build.zig.zon")]
[group("test")]
package:
    nix build .#ziglint --print-build-logs
    ./result/bin/ziglint --version

[doc("Compile every target the release ships: aarch64-macos, aarch64-linux, x86_64-linux, x86_64-windows")]
[group("test")]
build-targets:
    #!/usr/bin/env bash
    set -euo pipefail
    for target in aarch64-macos aarch64-linux x86_64-linux x86_64-windows; do
        echo "building ${target}"
        zig build -Doptimize=fast -Dtarget="${target}"
    done

[doc("Lint the ast-grep rules, Zig, Nix, Markdown, the workflows, and this justfile: baskingspot-lint, zig fmt, nix fmt, oxfmt, actionlint, zizmor, and just --fmt. ziglint is its own business: `zig build test` runs it on src from source. docs/releases is history and stays as written")]
[group("lint")]
lint:
    baskingspot-lint src site.zig
    zig fmt --check src build.zig build.zig.zon site.zig
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md CHANGELOG.md docs/content docs/config.toml wrangler.jsonc .github .oxfmtrc.jsonc
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    zig fmt src build.zig build.zig.zon site.zig
    nix fmt
    oxfmt README.md AGENTS.md CHANGELOG.md docs/content docs/config.toml wrangler.jsonc .github .oxfmtrc.jsonc
    just --fmt

[doc("Print the Nix package-set hash after a dependency bump. Cold-fetches every dependency with `--fetch=all` and hashes the result; put the value in nix/package.nix")]
[group("build")]
nix-hash:
    #!/usr/bin/env bash
    set -euo pipefail
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    mkdir -p "$tmp/src" "$tmp/global" "$tmp/local"
    cp build.zig build.zig.zon "$tmp/src/"
    cd "$tmp/src"
    ZIG_GLOBAL_CACHE_DIR="$tmp/global" ZIG_LOCAL_CACHE_DIR="$tmp/local" \
        zig build --fetch=all --pkg-dir "$tmp/p"
    mkdir -p "$tmp/p"
    nix hash path "$tmp/p"

[doc("Regenerate docs/content/rules from src/docs/rules. The changelog page is the root CHANGELOG.md, which baskingspot-docs copies in")]
[group("docs")]
reference:
    zig build site

[doc("Build the site into zig-out/site/ziglint/: the guide, the rule reference, and the changelog. The router in baskingspot/site serves /ziglint/... from it")]
[group("docs")]
doc: reference
    baskingspot-docs build ziglint

[doc("Edit the guide with live reload (http://127.0.0.1:1111)")]
[group("docs")]
guide: reference
    baskingspot-docs serve ziglint

[doc("Deploy the rendered site to Cloudflare as an assets-only Worker (config in wrangler.jsonc). Needs CLOUDFLARE_API_TOKEN in the environment, plus CLOUDFLARE_ACCOUNT_ID if the token can see more than one account")]
[group("docs")]
doc-deploy: doc
    wrangler deploy

[doc("Build one release target into the prefix DIR, so the program lands in DIR/bin. The shared release workflow bundles it: the archive name and layout are the org's, not this repo's")]
[group("release")]
release-build TARGET DIR:
    zig build -Doptimize=fast -Dstrip -Dtarget={{ TARGET }} --prefix {{ DIR }}

[doc("Tag a release and push the tag, which starts the release workflow. Checks first: a clean tree on main, level with origin")]
[group("release")]
release VERSION:
    #!/usr/bin/env bash
    set -euo pipefail
    test -z "$(git status --porcelain)" || { echo "the tree is not clean" >&2; exit 1; }
    test "$(git branch --show-current)" = main || { echo "not on main" >&2; exit 1; }
    git fetch --quiet origin main
    test "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" || { echo "main is not level with origin" >&2; exit 1; }
    git tag -s "v{{ VERSION }}" -m "v{{ VERSION }}"
    git push origin "v{{ VERSION }}"

[doc("Everything CI runs: the gate, the Nix package, the cross-target compile, the lint, the language-server smoke test, and the docs build")]
[group("ci")]
ci: check package build-targets lint lsp-smoke doc
