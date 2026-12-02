# r2r-core Architecture

`r2r-core` is the shared compiler kernel beneath all `r2r` Ruby*-to-Rust dialects. Its design follows a strict rule: **no inheritance hierarchies** and **dialect-neutral kernel boundaries**. Dialects compose the kernel through plain module aliases, frozen configuration values (`BodySurface`), and parameterized host installs (`R2rCore.install`).

## Dialect-Neutrality Boundary

The compiler core (`lib/r2r_core/*.rb`, `lib/r2r_core/host/*.rb`) never imports or depends on any dialect gem:

- `R2rCore::Dialects` keeps an empty registry until `Dialects.load_all` discovers `lib/r2r_dialect/<name>.rb` files on `$LOAD_PATH`, in installed gems, or in `R2R_DIALECT_HOME`.
- `test/test_r2r_core.rb` (`make check-fast`) verifies that `r2r-core` loads completely standalone and installs its host-bound modules into a minimal `ToyDsl` without any real dialect present.
- Two lightweight metadata tables intentionally live in the kernel for developer UX: `Dialects::Catalog::ENTRIES` (maps `.rbst` root keywords and `dsl:` domains to gem names so `r2r dialects` and `r2r install` can report missing dialects) and `Layout::TABLE` (pure path helpers for Rails-shaped project trees). Neither loads dialect code.
- Companion library [`r2r-laws`](https://github.com/rajangdavis/r2r-laws) goes even further: `test/test_laws_layering.rb` regex-checks every file under `lib/laws/` to ensure zero dialect names or dialect-specific concepts ever leak in.

## The Four Kernel Layers

### Layer 1: Plain Dialect-Neutral Modules (`lib/r2r_core/`)

Stateless helpers and plain data structures that need nothing from a dialect. Dialects call them directly or alias them (for example, `AxumDsl::Suggest = R2rCore::Suggest`).

#### Core Compiler Helpers

| Module / File | Responsibility |
|---|---|
| `Suggest` (`suggest.rb`) | Levenshtein edit distance and "did you mean" candidate matching for compile errors. |
| `Types` (`types.rb`) | Canonical scalar table (`TYPES`: `:i32`, `:i64`, `:f64`, `:bool`, `:string`) and `HELPER_TYPES` (lists and trailing-`?` nilables). |
| `CompositeTypes` (`composite_types.rb`) | Typed maps (`map(:i64)` -> Rust `BTreeMap<String, i64>`), struct lists, and dynamic optional tables (`OptTable`, `OptOfTable`, `MapTable`). |
| `RegexTranslate` (`regex_translate.rb`) | Pure Onigmo-to-Rust `regex` crate translator; expands ASCII `\d`/`\w`/`\s` and rejects unsupported lookarounds or backreferences instead of guessing. |
| `BindingDsl` & `Opaque` (`binding_dsl.rb`) | Runtime no-op DSL (`crate`, `rust_item`, `rust`, `rust_file`, `no_reference`, `example`) and `Opaque` base class for vetted crate bindings (required on demand; defines top-level `I32`/`I64`). |
| `Diagnostic` & `Diag` (`diagnostic.rb`, `diag.rb`) | Structured 1-based span diagnostics (`path`, `line`, `col`, `end_line`, `end_col`, `severity`, `code`, `message`, `fixes`, `related`) and `R2rCore::CompileError`. |
| `DeclHeader` (`decl_header.rb`) | Pure per-declaration AST headers (`FieldHeader`, `Span`) separated from cross-reference validation so edits elsewhere cannot invalidate a header. |
| `RustSnippets` (`rust_snippets.rb`) | Shared overflow-checked integer arithmetic helpers (`ARITH_ERROR`) and `String#to_i`/`Integer()` Rust snippets, emitted on demand to preserve `rustc` dead-code checks. |
| `Toolchain` (`toolchain.rb`) | Canonical pinned Rust toolchain (`RUST = "1.100.0"`, written as `rust-toolchain.toml`). |
| `Layout` (`layout.rb`) | Pure path resolution for Rails-shaped multi-file project layouts (`config/application.rbst`, `app/models`, `app/controllers`, `config/routes.rbst`, `db/schema.rbst`, `test/laws`) versus legacy flat roots. |
| `Incr` (`incr.rb`) | Salsa-style incremental query engine (`R2rCore::Incr::Db`) with revision tracking, dependency recording, and early cutoff. |
| `MainFn` (`main_fn.rb`) | Generates the Rust `main()` entry point for composed binaries, coordinating `Entry` flags (`async`, `attribute`, `serves`, `from`, `main_thread`). |

#### Cross-Dialect Contracts & Unified LSP

- **Contracts:** `Dialects`, `Dialects::Catalog`, `Compose`, `Exposed`, `Shapes`, `Verbs` (including two-pass `Verbs::Queue` and `Incr`-cached body lowering), `Wire` (`r2r1` binary codec + `wire/runtime.rs`), and `Settings` (`settings/runtime.rs`). See [compose.md](compose.md).
- **Unified LSP (`lib/r2r_core/lsp/`):** `Forwarder`, `Server`, `Client`, `Session`, `Diagnostics`, `Framing`, `Position`, `Tokens`, `Uri`, `External`. See [lsp-and-dialects.md](lsp-and-dialects.md).

### Layer 2: Shared Body Compiler (`body.rb`, `body_surface.rb`, `body_rescue.rb`)

One Ruby*-to-Rust transpiler (`R2rCore::Body`) handles expression typing, statements, control flow, string/list/map methods, regex calls, overflow-checked math, and structured `begin ... rescue` regions (`Body::Rescue`).

Rather than subclassing `Body` or duplicating transpiler code, each dialect builds a frozen `R2rCore::BodySurface` via `BodySurface.build(host:, context:, refused:, receivers:, calls:, statements:, values:, lists:, structs:, ivars:)` and passes it to `R2rCore::Body.new(surface, ...)`. See [body-and-bindings.md](body-and-bindings.md).

### Layer 3: Host-Bound Installs (`lib/r2r_core/host/*.rb`)

Eight reusable compiler subsystems need direct access to a dialect's own constants (`CompileError`, `Diag`, `Body`, `SIG`, `SNAKE`, `RUST_KW`, `rstr`, etc.). Calling:

```ruby
R2rCore.install(MyDialect, :type_names, scalars: { time: "Time" }, struct_fields: { "upload" => "Upload" })
```

sets `MyDialect::R2R_HOST = MyDialect`, stores the keyword options in `MyDialect::R2R_PARAMS[:type_names]` (frozen), and calls `module_eval` on `lib/r2r_core/host/<name>.rb` inside `MyDialect`.

| Host Feature | Installed Module | Key `R2R_PARAMS` & Role |
|---|---|---|
| `:bindings` | `Bindings` | Parses `bindings/*.rb` with Prism (never executes them), resolves typed `Fn` signatures, `Opaque` records, and `rust` templates. |
| `:cargo_build` | `CargoBuild` | `name:` (map file `<name>.map.json`). Runs `cargo` and translates `rustc` diagnostics in generated `.rs` files back to `.rbst` file/line spans. |
| `:json_literal` | `JsonLiteral` | Parses DSL JSON literals (`meta:`, `input_schema:`, `schema:`) with JSON integer range checks and renders `serde_json::json!(...)`. |
| `:lockfile` | `Lockfile` | `Lockfile.pin(dir, vetted)` copies the dialect's vetted `Cargo.lock` into the generated crate and prunes unused crates while keeping locked versions. |
| `:notify` | `Notify` | `prefix:` (e.g. `AXUM_DSL`). Structured warnings & notices gated by `<PREFIX>_WARN` and `<PREFIX>_NOTICE` (`all`, `none`, or comma-separated codes). |
| `:rbi` | `Rbi` | Emits Sorbet `.rbi` declarations from compiled IR for helpers and binding record fields across DSL scopes. |
| `:reader_common` | `ReaderCommon` | Shared AST block walker (`each_child`, call validation against `SIG`, typed arguments, helper params, and field defaults). |
| `:type_names` | `TypeNames` | `scalars:`, `struct_fields:`. Formats internal type symbols as Sorbet-style names for type inspection and error messages. |

### Layer 4: Shared Vetted Bindings (`lib/r2r_core/bindings/`)

Bindings used across multiple dialects live once in `r2r-core` instead of being copied per dialect:

- `R2rCore::SHARED_BINDINGS_DIR` (`lib/r2r_core/bindings/`) currently ships `jiff.rb`, `jiff_ref.rb`, and `jiff_ui.rb`.
- `R2rCore::VETTED_BINDING_CRATES = { "jiff" => "0.2" }` records shared crates vetted across the ecosystem (`R2rCore.vetted_binding_crate?(name, version)`).
- `R2rCore.shared_binding_path(name, ui: false)` resolves the UI variant (`<name>_ui.rb`) when `ui: true` and falls back to `<name>.rb`.

## Supply-Chain & Build Guarantees

1. **Vetted `Cargo.lock` & `--locked` builds:** Every dialect ships a pre-resolved, audited `lib/<dialect>/vetted/Cargo.lock` (refreshed via `make vet-lock`). `Lockfile.pin` seeds each generated crate from that lockfile and rejects any unvetted dependency unless the user explicitly adds an external `rust_crate` (which emits a visible notice and drops `--locked`).
2. **Auditable release binaries:** Release builds (`--release`) for auditable dialects and compositions invoke `cargo auditable build --release` (`Compose.build_command`), embedding compressed dependency SBOM metadata into the binary so `cargo audit bin BINARY` verifies deployed artifacts against RustSec advisories without source code.
3. **License & advisory enforcement (`deny.toml` / `cargo-audit`):** Dialects pair `vetted/Cargo.lock` with `deny.toml` and `make audit` to block unapproved licenses and known vulnerabilities before code ships.
4. **Pinned Rust toolchain:** Every emitted crate includes `rust-toolchain.toml` from `R2rCore::Toolchain` so local builds, CI, and container hooks use the same `rustc` version.
5. **Source-mapped `rustc` diagnostics:** Emitters record Rust-line-to-DSL-line ranges in `<name>.map.json` (and `Compose.source_map` merges maps across multi-part binaries). If `rustc` ever emits an error in generated code, `CargoBuild` rewrites the location to the originating `.rbst` declaration.

---

Next: [Multi-Dialect Composition](compose.md) · [Body Compiler & Bindings](body-and-bindings.md) · [LSP & Dialect Authoring](lsp-and-dialects.md)
