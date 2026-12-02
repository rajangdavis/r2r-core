# Unified LSP, Dialect Discovery & Authoring Guide

A single `r2r lsp` process provides diagnostics, quick fixes, hover, completion, definitions, references, inlay hints, document symbols, and semantic tokens across every installed `r2r` dialect, `compose` files, and configured external languages.

## Unified Language Server (`r2r lsp`)

### Architecture (`lib/r2r_core/lsp/`)

| Component | Role |
|---|---|
| `Lsp::Forwarder` (`forwarder.rb`) | Main stdio multiplexor launched by `r2r lsp`. Routes each open document by root keyword or file type, lazily spawns child dialect/external servers, merges capabilities, and executes `r2r.installDialect` quick fixes. |
| `Lsp::Server` (`server.rb`) | In-process LSP handler for `compose` files (`R2rCore::Compose.read`), publishing `Diagnostic` errors and their machine-applicable quick fixes. |
| `Lsp::Session` (`session.rb`) | Minimal base stdio LSP server (JSON-RPC 2.0, full sync, `publishDiagnostics`, `codeAction`) that simple dialects subclass by implementing `analyse(uri, text)`. |
| `Lsp::Client` (`client.rb`, `client/`) | Embeddable Rust member crate (`r2r-lsp-client`) used by UI dialects (`gpui_dsl`) to spawn and talk to a language server via `connect ..., over: :lsp`. |
| `Lsp::Framing` (`framing.rb`) | `Content-Length` stdio JSON-RPC framing and optional `R2R_LSP_LOG=FILE` traffic/crash logging. |
| `Lsp::Diagnostics` (`diagnostics.rb`) | Converts `R2rCore::Diagnostic` / `CompileError` into 0-based UTF-16 LSP diagnostics and `CodeAction` quick fixes. |
| `Lsp::Position` (`position.rb`) | Converts 1-based byte columns to 0-based UTF-16 code units (critical for non-ASCII lines). |
| `Lsp::Tokens` (`tokens.rb`) | Dialect-neutral Prism semantic token provider (`comment`, `string`, `number`, `keyword`, `type`, `variable`, `property`, `symbol`, `function`) for `.rbst` files. |
| `Lsp::Uri` (`uri.rb`) | Bidirectional `file://` URI percent-encoding/decoding. |
| `Lsp::External` (`external.rb`) | External server routing for `:ruby`, `:rust`, and `:markdown` with per-language/global concurrency caps, LRU eviction, idle reaping, hard `Cargo.toml` guard for Rust, crash circuit breaker (`BACKOFFS = [1.0, 5.0, 15.0]`), and zero-dependency Markdown/Rust token fallbacks. |

### How `.rbst` Routing Works

1. On `didOpen` (and whenever `didChange` alters the root keyword), `Forwarder#route_for` inspects the document's root keyword via `R2rCore::Dialects.root_of(text)` (and `fragment dsl: :domain` via `Dialects.fragment_dsl`).
2. **`compose` files** are validated directly in-process by `Lsp::Server`.
3. **Registered dialect roots** forward to the child process registered via `Dialects.register_lsp(roots:, command:, domain:)`.
4. **Known-but-uninstalled dialects** (`Dialects::Catalog`) emit a diagnostic with an `r2r.installDialect` code action so editors can install the missing dialect and immediately reroute open documents.
5. **Files without a recognized DSL root** receive a clear warning (`Dialects.no_dsl`) and null responses.

Set `R2R_LSP_LOG=/path/to/lsp.log` to trace all JSON-RPC traffic and child crashes.

## Dialect Discovery & Installation

### `r2r dialects [DIR]`

Scans `DIR` (skipping `.git`, `target`, `build`, `node_modules`, `vendor`, `tmp`) for `.rbst` files and `compose` declarations using `R2rCore::Dialects::Catalog.scan_project(dir)`, printing each dialect's gem name, domain, load/LSP status, and file count. Exits `0` if every required dialect is loaded, or `1` if any are missing.

### `r2r install DSL [--path DIR]` & `R2R_DIALECT_HOME`

Installs a dialect gem into `R2R_DIALECT_HOME` (defaulting to `~/.local/share/r2r/gems`) without polluting global Ruby gemsets:

```sh
r2r install rmcp_dsl                  # install from configured gem source
r2r install clap_dsl --path ../clap_dsl  # install from a local checkout
```

At startup, `R2rCore::Dialects.load_all(search_dir:)` discovers every `lib/r2r_dialect/<name>.rb` file across:

- local sibling checkouts / `$LOAD_PATH`,
- installed RubyGems, and
- `R2R_DIALECT_HOME` (`Catalog.dialect_lib_dirs`).

### Dialect Registration File (`lib/r2r_dialect/<name>.rb`)

Each dialect exposes itself to the kernel by shipping `lib/r2r_dialect/<name>.rb`:

```ruby
require "rbconfig"
require "r2r_core"
require "my_dsl"

R2rCore::Dialects.register(
  root: :my_root,
  name: "my_dsl",
  domain: :my_domain,
  entry: R2rCore::Dialects::Entry.new(fn: "run", async: false, attribute: nil, serves: false, from: "run_from"),
  schema: MyDsl::SIG,
  read: ->(file) { MyDsl.read(file) },
  part: ->(file, connect: nil) { MyDsl::Emit.part(MyDsl.read(file), file, connect: connect) },
  build: ->(file, out:, emit_only:, release:) { MyDsl.build(file, out: out, emit_only: emit_only, release: release) }
)

R2rCore::Dialects.register_lsp(
  roots: %i[my_root],
  domain: :my_domain,
  command: [RbConfig.ruby, File.expand_path("../../exe/my_dsl", __dir__), "lsp"]
)
```

Note: dialects that only want lightweight LSP discovery (such as `axum_dsl` today) can call `register_lsp` after requiring only `r2r_core`, keeping `r2r lsp` startup fast because the dialect's server runs in its own child process.

## Checklist: Authoring a New `r2r` Dialect

1. **Create gem structure & dependencies:** Depend on `r2r-core ~> 0.1` and `r2r-laws ~> 0.1`; pin Ruby `>= 3.3` and emit `R2rCore::Toolchain::TEXT` (`rust-toolchain.toml`).
2. **Choose root keyword & `dsl:` domain:** Pick an unambiguous root keyword (e.g. `temporal`, `tui`) and domain symbol (`:temporal`, `:tui`), and add an entry to `R2rCore::Dialects::Catalog::ENTRIES` if it should appear in `r2r dialects` / `r2r install`.
3. **Alias Layer 1 helpers & install Layer 3 host modules:** Alias `Suggest`, `CompositeTypes`, `RegexTranslate`, `Opaque`, `BindingDsl`, `Types`, and call `R2rCore.install(self, ...)` for `:reader_common`, `:bindings`, `:json_literal`, `:lockfile`, `:cargo_build`, `:notify`, `:rbi`, and `:type_names` with your `R2R_PARAMS`.
4. **Build your `BodySurface`:** Define `context`, `refused`, `receivers`, `calls`, `statements`, `values`, `lists`, `structs`, and `ivars` via `R2rCore::BodySurface.build`, and lower bodies via `R2rCore::Body` / `R2rCore::Verbs`.
5. **Wire composition (optional):** Supply `entry:` (`Dialects::Entry`), `part:` (`Dialects::Part` with `map:` for source-mapped `rustc` errors), `read:`, `schema:` (marking `exposes: :operation` or `takes: :operation` for `R2rCore::Exposed`), and `client:` if your dialect serves operations.
6. **Register with `r2r-core`:** Ship `lib/r2r_dialect/<name>.rb` calling `Dialects.register` and `Dialects.register_lsp` (pointing at `exe/<dialect> lsp`, subclassing `Lsp::Session` or providing full LSP features).
7. **Integrate `r2r-laws`:** Support `law` declarations via `Laws::Decl.read` and emit seeded `proptest` suites via `Laws::Proptest` (plus `Laws::Wire` if emitting `r2r1` wire records).
8. **Vet supply chain & add tests:** Ship `lib/<dialect>/vetted/Cargo.lock` and `deny.toml`; provide `make test-fast` / `make check-fast` (Ruby unit, refusal, golden, and LSP tests), `make test-cargo` (`--locked` under `-Dwarnings`), `make vet-lock`, and `make audit`.

---

See also: [Architecture](architecture.md) · [Multi-Dialect Composition](compose.md) · [Body Compiler & Bindings](body-and-bindings.md) · [`r2r-core` README](../README.md)
