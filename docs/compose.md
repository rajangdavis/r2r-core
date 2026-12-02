# Multi-Dialect Composition & Cross-Dialect Contracts

`compose` is `r2r-core`'s own root keyword — no dialect owns it. A `compose` file stitches multiple `.rbst` parts written in different dialects (for example, an `rmcp_dsl` server, a `clap_dsl` CLI, and a `gpui_dsl` or `ratatui_dsl` UI) into **one single Rust binary** with statically checked cross-part contracts.

Composition files are parsed with Prism (`R2rCore::Compose.read`) and never executed as Ruby.

## Composition DSL (`compose NAME do ... end`)

### Annotated Example

```ruby
compose "raj-daemon" do
  # Optional external shapes file containing `shapes do shape NAME do ... end end`
  shapes "shapes.rbst"

  # Inline kernel-owned shape: dialect files never name shapes; Compose checks field compatibility
  shape :pair do
    field :a, :i32
    field :b, :i32, optional: true
  end

  # External operation contract (not compiled into this binary; checked at compose time)
  part :calc, external: true do
    operation :add do
      field :a, :i32
      field :b, :i32
    end
    operation :sum, takes: :pair
  end

  # External stdio language server started by a connected consumer over :lsp
  part :language, external: true, command: "r2r lsp"

  # In-binary dialect parts: `dsl:` names the dialect's domain and must match the file's root keyword
  part :daemon, dsl: :mcp                           # resolves daemon.rbst beside this compose file
  part :cli, "tools/cli.rbst", dsl: :cli           # explicit relative path
  part :editor, "ui/app.rbst", dsl: :ui, crate: :gpui  # CRATE_DOMAINS (:ui) specifies the toolkit crate

  output :binary do
    # Long-running servers: `raj-daemon serve` runs all served parts; `raj-daemon serve daemon` runs one
    serve :daemon

    # Default entry point for bare invocations; other command parts dispatch as `raj-daemon PART ...`
    entry :editor

    # Checked cross-part wiring over :mcp (client generated in src/<provider>/client.rs)
    connect :cli, to: :daemon, over: :mcp do
      operation :sum, takes: :pair
    end
    connect :editor, to: :daemon, over: :mcp

    # Kernel-owned :lsp transport: hands `command` argv to the consumer's dialect
    connect :editor, to: :language, over: :lsp
  end
end
```

Build with:

```sh
r2r build compose.rbst -o build/raj-daemon --release
```

### Top-Level Directives

- **`shapes "PATH"`**: loads kernel-owned `shape` definitions from a separate `shapes do ... end` file.
- **`shape :name do field :f, :type[, optional: true] end`**: declares a named field contract owned by the kernel. Dialect files stay decoupled from shape names; `R2rCore::Shapes.differences` checks that a provider operation's fields match the shape (exact names, types, and `optional:` flags, in any order).
- **`part :name[, "path.rbst"], dsl: :domain[, crate: :name]`**: includes a dialect `.rbst` file as a module (`src/<name>.rs`, extra files under `src/<name>/`). If the path is omitted, `<name>.rbst` beside the compose file is used. Domains in `Compose::CRATE_DOMAINS` (`:ui`) also pass `crate:` (for example, `crate: :gpui`).
- **`part :name, external: true do operation :op ... end`**: declares a contract-only external provider not compiled into the binary (`Member#contract? == true`). Operations declare fields or `takes: :shape_name` using `Compose::CONTRACT_TYPES` (`Exposed::FIELD_TYPES.keys`).
- **`part :name, external: true, command: "..."`**: declares an external stdio process (such as `r2r lsp`) reachable via `over: :lsp`.
- **`output :binary do ... end`**: defines how parts are assembled into one executable (`OUTPUT_KINDS = %i[binary]`).
  - **`serve :p1[, :p2, ...]`**: wires long-running server parts (`Entry#serves == true`) under the `serve` subcommand. A server part named in `connect` but omitted from `serve` is tracked in `Spec#outside` (only its client is compiled into the binary).
  - **`entry :part`**: designates the part handling bare invocations (`PROGRAM ...`). Additional non-server command parts dispatch as `PROGRAM PART ...` through `Entry#from`.
  - **`connect :consumer, to: :provider, over: :transport [do ... end]`**: wires a consumer part to one or more providers (`to: [:p1, :p2]` is supported). Optional block lines can assert `operation :op, takes: :shape` or resolve/hide clashing operation names.

## Cross-Dialect Contracts & Transports

### `R2rCore::Exposed` (`exposed.rb`)

Dialects opt into composition without hardcoding kernel knowledge by annotating their schema table (`SIG`) as plain data:

- `exposes: :operation` — marks the keyword whose IR entries are callable operations (`Exposed.derive(schema, ir, path)` returns `{ name:, about:, input:, output:, effect: (:read | :write), source: }`).
- `takes: :operation` — marks a consumer keyword capable of accepting wired operations, along with `types:` (accepted subset of `Exposed::FIELD_TYPES`: `string`, `i32`, `i64`, `f64`, `bool`, `string_list`, `i64_list`, `f64_list`).
- `over:` — declares supported transports and IR preconditions (for example, `{ mcp: { need: { "transport" => "http" }, hint: "..." } }`).
- `lsp: true` — marks a consumer dialect able to accept `connect ..., over: :lsp`.

### Transports: `:mcp` and `:lsp`

- **`:mcp`**: the provider dialect's `client:` callback emits `src/<provider>/client.rs` (wired into `main.rs` as `mod <provider>_client;`) with one async function per kept operation and its Cargo dependencies merged into the composed `Cargo.toml`. The consumer dialect receives `connect: [{ operations:, client:, provider: }]` when its `part` callback runs, and generates commands/effects calling `crate::<provider>_client::<operation>`.
- **`:lsp`**: the kernel's built-in language server transport. `Compose` passes the external part's `command` argv to the consumer dialect (such as `gpui_dsl`, which pairs it with `R2rCore::Lsp::Client`, the `r2r-lsp-client` Rust member crate).

### `R2rCore::Settings` (`settings.rb` & `settings/runtime.rs`)

Whenever a composed binary connects to a provider (adding `--<provider>-addr` / `<PROVIDER>_ADDR`) or a dialect uses declared settings, the kernel embeds the pure, std-only `settings` Rust module (`R2rCore::Settings.runtime`).

Precedence is fixed and deterministic:

1. **Command-line flag** (`--<name>`): wins; if the corresponding env var is also set, `Resolved.warning` reports `--<flag> <val> overrides <ENV>=<val>` (even if both values match).
2. **Environment variable** (`<ENV>`): used with no warning.
3. **Default**: used with no warning.
4. **None present**: returns `Err` naming both the flag and environment variable.

Typed parsing runs *after* resolution; parse errors always cite the winning `Resolved.source` and never silently fall back to a lower-precedence source.

### `R2rCore::Wire` (`wire.rb` & `wire/runtime.rs`) — `r2r1` Binary Framing

`R2rCore::Wire` compiles record definitions into a canonical, std-only Rust binary codec (`r2r1`) with deterministic structural fingerprints:

- **Frame layout:** `fingerprint (8 bytes)` | `payload length (unsigned LEB128 varint)` | `payload` | `CRC-32 IEEE (4 bytes LE over all preceding bytes)`.
- **Shape & fingerprint:** Canonical grammar `r2r1;Name{field:type?@N,...}` hashed with SHA-256 (first 8 bytes / 16 lowercase hex digits). Constraints and defaults do not alter the fingerprint.
- **Wire types:** `string`, `i32`, `i64`, `f64` (canonical NaN `0x7ff8000000000000`, `-0.0` preserved), `bool` (`0`/`1`), `string_list`, `i64_list`, `f64_list`, optional forms (`?` / `opt<T>`), nested records (up to `MAX_DEPTH = 8`), `list(Record)`, and `map(V)` (keys strictly increasing in UTF-8 byte order; unsorted/duplicate keys refused).
- **Recursive cycles:** Allowed only when a cyclic field declares `max_depth: N` (`1..=1024`) and the cycle has an escaping optional/list/map field. Direct recursive record edges emit `Box<T>` in Rust.
- **Decode safety:** Counts are validated against remaining bytes before allocation; `Laws::Domain` constraints (`min`, `max`, `enum`, `min_length`, `max_length`, `min_items`, `max_items`) are enforced on decode (`pattern` is refused in the std-only runtime); refusals include the full frame CRC-32.

### `R2rCore::Verbs` (`verbs.rb`)

`Verbs` provides a unified body-lowering interface (`Verbs.lower(ctx, frame)`) across slots (`:tool`, `:prompt`, `:message`, `:resource`, `:complete`, `:helper`, `:binding`, `:command`, `:law`, `:route`) and modes (`:body`, `:helper`, `:def`).

- `Verbs::Queue` enables two-pass lowering so all declaration errors (duplicate names, invalid params/URIs) surface before body errors while preserving deterministic regex ID (`RE_n`) allocation order.
- `Verbs.with_incr(db)` memoizes body lowering inside an `R2rCore::Incr::Db` keyed by a content stamp of the AST and environment.

## Dialect Integration Structs: `Entry` & `Part`

Defined in `r2r-core/lib/r2r_core/dialects.rb`, these two structs are the complete contract between a dialect and `Compose` / `MainFn`.

### `R2rCore::Dialects::Entry`

Describes the Rust entry function a dialect's module exposes for `MainFn` to call (returning `std::process::ExitCode`):

| Field | Type / Meaning |
|---|---|
| `fn` | Rust function name inside the part module (e.g. `"run"`). |
| `async` | Boolean: whether `main` must `.await` the entry function. |
| `attribute` | Optional runtime macro attribute needed on `main` (e.g. `"#[tokio::main]"`), or `nil`. |
| `serves` | Boolean: marks a long-running server; `compose`'s `serve` directive only accepts parts with `serves: true`. |
| `from` | Optional alternate entry `fn(Vec<std::ffi::OsString>) -> ExitCode` used when a non-`entry` command part runs as `PROGRAM PART ...`. |
| `main_thread` | Boolean: marks toolkits (such as `gpui` / `ratatui`) that must execute on the OS main thread; if the binary also serves, `MainFn` starts served parts on a background thread first. |

### `R2rCore::Dialects::Part`

Returned by a dialect's `part:` callback (`Part.from_cargo` parses an existing `Cargo.toml` into `deps`, `dev_deps`, and `profile`):

| Field | Type / Meaning |
|---|---|
| `source` | Rust module source for `src/<part>.rs` (everything except `fn main`). |
| `files` | Extra Rust files `{ relative_path => text }` written under `src/<part>/` so `mod x;` resolves naturally. |
| `deps` | Cargo `[dependencies]` map `{ crate_name => requirement_rhs }`. |
| `dev_deps` | Cargo `[dev-dependencies]` map `{ crate_name => requirement_rhs }`. |
| `profile` | Cargo `[profile.<name>]` settings hash (e.g. `{ "release" => { "overflow-checks" => "true" } }`), or `nil`. |
| `auditable` | Boolean: whether `--release` builds route through `cargo auditable`. |
| `serve_flag` | Optional `{ name:, env:, default:, placeholder: }` flag passed to `pub fn set_flag(program: &str, value: Option<String>)` before serving. |
| `map` | Optional source map `{ "source" => dsl_path, "ranges" => [{ "from", "to", "dsl_line", "what", ... }] }` merged by `Compose.source_map` for `rustc` error mapping. |
| `crates` | Optional member crates `{ relative_path => text }` written under `<part>/`; folders with a `Cargo.toml` become Cargo workspace members. |
| `workspace_deps` | Optional `[workspace.dependencies]` hash for parts that emit member `crates`. |

---

See also: [Architecture](architecture.md) · [Body Compiler & Bindings](body-and-bindings.md) · [LSP & Dialect Authoring](lsp-and-dialects.md)
