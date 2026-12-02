# r2r-core

The dialect-neutral Ruby*-to-Rust compiler kernel, multi-dialect composition engine, and unified CLI/LSP powering the `r2r` ecosystem.

`r2r` compiles Prism-parsed `.rbst` files (a statically typed, closed Ruby subset — Ruby*) into single `--locked` Rust binaries with **zero Ruby runtime in production**. The compiler parses `.rbst` declarations and bodies with Prism, never executes user DSL code at compile time, verifies types and cross-dialect contracts ahead of time, pins dependencies against vetted `Cargo.lock` files, and maps `rustc` diagnostics back to `.rbst` source lines.

## Ecosystem Map

| Project | Root Keyword(s) | `dsl:` Domain | Target Rust Stack | Documentation |
|---|---|---|---|---|
| **`r2r-core`** | `compose` | *(kernel)* | Shared compiler kernel, `r2r` CLI, `r2r lsp`, `r2r1` wire codec | [README](README.md) · [Docs](#documentation) |
| **`r2r-laws`** | `law` *(via dialect)* | *(testing)* | Seeded `proptest` property tests & `r2r1` wire codec laws | [README](https://github.com/rajangdavis/r2r-laws) |
| **`axum_dsl`** | `application`, `server`, `model`, `controller`, `routes`, `concern`, `application_controller` | `:web` | Axum + Tokio + SQLx (web services & MVC apps) | [README](https://github.com/rajangdavis/axum_dsl) |
| **`rmcp_dsl`** | `mcp` *(+ `fragment dsl: :mcp`)* | `:mcp` | `rmcp` + Tokio (stdio & HTTP MCP servers) | [README](https://github.com/rajangdavis/rmcp_dsl) |
| **`clap_dsl`** | `cli` | `:cli` | `clap` (typed command-line tools) | [README](https://github.com/rajangdavis/clap_dsl) |
| **`gpui_dsl`** | `ui` *(+ `fragment dsl: :ui`, `crate: :gpui`)* | `:ui` | `gpui` (GPU-accelerated desktop GUIs) | [README](https://github.com/rajangdavis/gpui_dsl) |
| **`ratatui_dsl`** | `tui` *(+ `fragment dsl: :tui`)* | `:tui` | `ratatui` + `crossterm` (terminal UIs) | [README](https://github.com/rajangdavis/ratatui_dsl) |
| **`jiff_dsl`** | `temporal` *(+ `fragment dsl: :temporal`)* | `:temporal` | `jiff` (IANA timezones, calendars, SLAs, DST-safe schedules) | [README](https://github.com/rajangdavis/jiff_dsl) |

## Architecture at a Glance

`r2r-core` is organized into four clean layers with no inheritance hierarchies:

1. **Plain dialect-neutral modules (`lib/r2r_core/`):** Core helpers (`Suggest`, `CompositeTypes`, `RegexTranslate`, `BindingDsl`/`Opaque`, `Diag`/`Diagnostic`, `DeclHeader`, `Types`, `RustSnippets`, `Toolchain`, `Layout`, `Incr`, `MainFn`), cross-dialect contracts (`Wire`, `Shapes`, `Verbs`, `Exposed`, `Settings`, `Compose`, `Dialects`), and the unified LSP infrastructure (`lib/r2r_core/lsp/`).
2. **Shared body compiler (`body.rb`, `body_surface.rb`, `body_rescue.rb`):** One Ruby*-to-Rust transpiler (`R2rCore::Body`). Each dialect supplies a frozen `R2rCore::BodySurface` describing its context built-ins, refusals, receiver handlers, statement/value hooks, and optional error kinds.
3. **Host-bound installs (`lib/r2r_core/host/*.rb`):** Eight shared modules (`bindings`, `cargo_build`, `json_literal`, `lockfile`, `notify`, `rbi`, `reader_common`, `type_names`) installed via `R2rCore.install(Dialect, :feature, **params)` so dialect constants resolve naturally with per-dialect options in `R2R_PARAMS`.
4. **Shared vetted bindings (`lib/r2r_core/bindings/`):** Cross-dialect crate bridges (`jiff.rb`, `jiff_ref.rb`, `jiff_ui.rb`; `VETTED_BINDING_CRATES = { "jiff" => "0.2" }`) resolved via `R2rCore.shared_binding_path`.

See [docs/architecture.md](docs/architecture.md) for the full kernel specification.

## `r2r` CLI (`exe/r2r`)

```sh
r2r build FILE [-o DIR] [--release] [--emit-only]  # build a single-dialect .rbst file or a `compose` app
r2r lsp                                            # unified stdio LSP forwarding to each dialect & external server
r2r dialects [DIR]                                 # scan DIR for .rbst files and report dialect load/LSP status
r2r install DSL [--path DIR]                       # install a dialect gem into R2R_DIALECT_HOME
```

- `-o`, `--out DIR`: target crate directory (defaults to `build/<name>` for single-dialect files or `build/<compose-name>` for compositions).
- `--release`: build in release mode (routed through `cargo auditable` when any part sets `auditable: true`).
- `--emit-only`: write the generated Rust crate/workspace and stop before invoking Cargo.
- `R2R_LSP_LOG=FILE`: write framed LSP traffic and crash diagnostics to `FILE`.

## Install & Requirements

- **Ruby:** `>= 3.3` (gemspec requirement; tested on Ruby `4.0.7` via `.tool-versions`, with Prism built in).
- **Rust toolchain:** Generated crates pin `rust-toolchain.toml` to `1.100.0` (`R2rCore::Toolchain::RUST`).
- **Auditable releases (optional):** `cargo install cargo-auditable --locked` for `--release` SBOM embedding.

```sh
make check-fast      # Ruby unit, layering, compose, wire, and LSP tests
gem build r2r-core.gemspec && gem install --no-document r2r-core-0.1.0.gem
```

Dialects depend on the kernel with `spec.add_dependency "r2r-core", "~> 0.1"` and, in local workspace development, `gem "r2r-core", path: "../r2r-core"`.

## Documentation

- [Architecture](docs/architecture.md) — The 4-layer kernel, dialect neutrality, host-bound installs, and supply-chain/build guarantees.
- [Multi-Dialect Composition](docs/compose.md) — `compose`, shapes, external contracts, transports (`:mcp`, `:lsp`), `r2r1` wire framing, settings, and `Entry`/`Part` structs.
- [Body Compiler & Bindings](docs/body-and-bindings.md) — `R2rCore::Body`, `BodySurface`, `BodyRescue`, closed types, regex translation, `BindingDsl`, and `Opaque` types.
- [LSP & Dialect Authoring](docs/lsp-and-dialects.md) — `r2r lsp` routing, `r2r dialects`/`install`, `R2R_DIALECT_HOME`, and the checklist for building a new dialect.
- [`r2r-laws`](https://github.com/rajangdavis/r2r-laws) — Seeded Rust `proptest` property testing and wire codec law verification.

## License

GNU Affero General Public License, version 3 only (`AGPL-3.0-only`).
