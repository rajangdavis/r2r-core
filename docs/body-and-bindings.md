# Ruby* Body Compiler & Typed Bindings

Every `r2r` dialect shares one Ruby*-to-Rust transpiler (`R2rCore::Body`) and one binding system (`R2rCore::BindingDsl`, `R2rCore::Opaque`, and host-installed `Bindings`). Instead of reimplementing expression typing or Rust codegen per dialect, a dialect describes its surface as plain data and hands it to the kernel.

## `R2rCore::Body` & `R2rCore::BodySurface`

`R2rCore::Body` (`lib/r2r_core/body.rb`) compiles Prism AST blocks (`body do |a, b| ... end`, helper bodies, and binding bodies) into typed Rust expressions and statements. Internally, every expression lowers to a triple `[rust, type, atomic]`, where `atomic` tracks whether the emitted Rust snippet is safe as an operand or receiver without extra parentheses.

### Configuring a Dialect via `BodySurface` (`body_surface.rb`)

A dialect builds a frozen `R2rCore::BodySurface` once (or per body when program-dependent) via `BodySurface.build(...)` and wraps custom hooks with `BodySurface.handler { |body, node, env| ... }`:

| Surface Field | Purpose |
|---|---|
| `host:` | Dialect module supplying `Diag` (`bad`, `nodename`), `TypeNames`, `JsonLiteral`, `Notify`, `SNAKE`, `RUST_KW`, and literal writers (`rstr`, `esc`, `rchar`). |
| `context:` | Request-context bare-name built-ins `{ name => [rust, type] }`. Reading one marks the generated Rust function as needing the request context. |
| `refused:` | Built-ins the shared body understands that this dialect intentionally forbids: `{ name => refusal_message }` (e.g. refusing MCP-only built-ins in a CLI dialect). |
| `receivers:` | Custom bare-receiver handlers `{ "srv" => BodyHandler }` for calls like `srv.foo(...)`, returning `[rust, type, atomic]`. |
| `calls:` | Bare-name value built-ins (`elicit(...)`, `setting(:x)`): `{ name => BodyHandler }` returning `[rust, type, atomic]`. |
| `statements:` | Bare-name statement built-ins (`progress(...)`, `log(...)`): `{ name => BodyHandler }` returning emitted Rust lines. Using a statement built-in as a value is refused. |
| `values:` | Methods on dialect-specific value tags returned by `calls`/`receivers`: `{ tag => BodyHandler }` called as `fn.call(body, call_node, env, receiver)`. |
| `lists:` | Dialect value tags that `each` may iterate over: `{ tag => element_type }`. |
| `structs:` | Synthetic struct definitions carried by dialect values so normal field access works on them. |
| `ivars:` | `nil` (default) refuses `@x = ...` and points to locals; passing a `BodyHandler` allows instance variables with dialect-specific checks. |

### Structured Error Handling: `Body::Rescue` (`body_rescue.rb`)

`begin ... rescue Kind => e ... end` and typed `raise` forms (`raise`, `raise Kind, msg`) are compiled once for every dialect using a **labelled Rust block** (not a closure), so `return`, guards, halts, and redirects inside the block still leave the enclosing function cleanly:

```rust
{
    let __r = 'rescue1: { /* statements */ Ok::<_, ERROR_TYPE>(VALUE) };
    match __r {
        Ok(__v) => __v,
        Err(__err1 @ (PATTERN)) => { /* rescue clause */ }
        Err(__err1) => return Err(__err1),
    }
}
```

Inside a rescue region, fallible `?` calls lower via `try_op` to `break 'rescue1 Err(...)`. A dialect that opts into typed rescues defines `CLASSES`, `GROUP` (`StandardError`), `PATTERNS`, `ERROR_TYPE`, `kind_error(kind, msg)`, `rescued_class_name_code(var)`, and optional `rescue_closure_message` on its `Body` class. Dialects that define no error kinds automatically refuse `begin ... rescue` with a clear diagnostic.

## Closed Type System

Ruby* has a closed, statically resolved type system defined across `Types` (`types.rb`), `CompositeTypes` (`composite_types.rb`), and `Body` (`body.rb`):

- **Scalars:** `:string` (`String`), `:str` (`&'static str` literals), `:i32` (`i32`), `:i64` (`i64`), `:f64` (`f64`), `:bool` (`bool`), plus unsized `:int` literals coerced to the target integer type.
- **Lists:** `:strs` (`Vec<String>`), `:i64s` (`Vec<i64>`), `:f64s` (`Vec<f64>`), and typed struct lists (`list(:Struct)`).
- **Typed Maps (`CompositeTypes`):** `map(:i64)`, `map(list(:string))`, `map(:Address)`, `map(map(:i64))` compile to Rust `BTreeMap<String, V>` (keys are always sorted, matching `serde_json` object ordering).
- **Nilables (`Option<T>`):** Fixed nilables (`:ostr`, `:oi32`, `:oi64`, `:of64`, `:obool`, `:ostrs`, `:oi64s`, `:of64s`, `:ojson`) plus dynamic `opt<...>` via `CompositeTypes::OptTable`. Values that may be `nil` (such as list indexing or optional fields) can only be consumed explicitly via `|| default`, `.nil?`, or `.to_s` — preventing silent null misuse.
- **Core methods (`Body::BASE_METHODS`):** Arithmetic (`+ - * / %`), comparisons (`== != < <= > >=`), boolean/unary (`! -@`), strings (`to_s`, `upcase`, `downcase`, `strip`, `gsub`, `sub`, `split`, `length`, `size`, `capitalize`, `start_with?`, `end_with?`, `include?`, `empty?`, `match?`, `reverse`, `index`, `tr`, `delete`, `squeeze`, `to_i`, `chars`, `lines`, `=~`), lists (`map`, `join`, `first`, `last`, `[]`, `each`, `select`, `reject`, `find`, `any?`, `all?`, `count`, `sort`, `uniq`, `partition`, `sum`, `min`, `max`, `to_a`, `tally`), integer loops (`times`, `upto`, `downto`), and maps (`[]`, `fetch`, `key?`, `has_key?`, `member?`, `keys`, `values`, `merge`).

## Overflow-Checked Integer Arithmetic

Ruby integers never silently wrap or overflow, while Rust panics in debug builds and wraps in release builds. `Body` emits calls to checked integer helpers from `R2rCore::RustSnippets` (`rust_snippets.rb`). When an integer operation overflows or divides by zero, it returns an explicit runtime error (`ARITH_ERROR`) stating the operator, operands, Rust type bounds (`min..=max`), and DSL source location. Only helpers actually referenced by a file are emitted, preserving `rustc` dead-code warnings.

## Regex Translation (`R2rCore::RegexTranslate`)

`RegexTranslate` (`regex_translate.rb`) is a pure Onigmo-to-Rust `regex` crate translator:

- Expands Ruby's ASCII-only shorthands (`\d`, `\w`, `\s`) into explicit ASCII classes (`0-9`, `0-9A-Za-z_`, whitespace) because Rust's `regex` crate defaults them to Unicode.
- Reconciles POSIX classes (such as `[[:word:]]`) where Onigmo and Rust differ.
- Raises `RegexTranslate::Unsupported` on constructs Rust's linear-time `regex` engine deliberately omits (lookarounds, backreferences) rather than silently altering semantics.

## Structured Diagnostics (`Diagnostic` & `Diag`)

Every compiler error produces an `R2rCore::Diagnostic` (`diagnostic.rb`) with 1-based line and character columns (`path`, `line`, `col`, `end_line`, `end_col`), `severity`, stable `code` (e.g. `E-BODY`, `E-READER`, `E-JSON`), `message`, optional `fixes` (machine-applicable text edits), and `related` spans. Renderers format diagnostics identically for CLI terminal output (`to_text`), JSON, and LSP (`R2rCore::Lsp::Diagnostics`) with Levenshtein typo suggestions from `R2rCore::Suggest`.

## Typed Bindings (`BindingDsl`, `Opaque`, & Host `Bindings`)

Bindings bridge vetted Rust crates into `.rbst` files without breaking compile-time Prism safety. A binding lives in `bindings/<name>.rb` next to the DSL file (or in `r2r-core/lib/r2r_core/bindings/` for shared bindings).

### How Bindings Work

The compiler **parses** `bindings/<name>.rb` with Prism (`lib/r2r_core/host/bindings.rb`) and never executes it during compilation. `R2rCore::BindingDsl` (`binding_dsl.rb`) makes those same files valid Ruby so test suites can execute the Ruby method bodies as reference implementations:

```ruby
module Slug
  extend T::Sig
  extend R2rCore::BindingDsl

  crate "heck", "0.5"

  rust "heck::AsKebabCase(text.as_str()).to_string()"
  sig { params(text: String).returns(String) }
  def self.kebab(text)
    text.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-|\z-/, "")
  end
end
```

- **Without `rust "..."`:** the Ruby body is compiled to Rust by `Body` and *is* the implementation.
- **With `rust "..."` (or `rust "...", async: true`):** the Rust template is the implementation; the Ruby body serves as the executable test reference (use `no_reference "reason"` only when no Ruby reference is possible, e.g. OS/clock access).
- **Other `BindingDsl` macros:** `crate(name, version, path:)`, `rust_item(code)` (emits helper Rust items/structs), `rust_file(path, as:)` (embeds an external `.rs` module), and `example(method, *args, expect:)`.
- **Supported binding types (`Bindings::TYPES`):** `String`, `Float`, `I32`, `I64`, `T::Boolean`, `T::Array[String]`, `T::Array[I64]`, `T::Array[Float]`, plus `Opaque` subclasses.

### `R2rCore::Opaque` Types

An `Opaque` class represents a Rust type owned by a binding that `.rbst` code passes between binding functions without inspecting its internals:

```ruby
class Value < MyDialect::Opaque
  type_rust "serde_json::Value", wire: true
end

class Match < MyDialect::Opaque
  type_rust "crate::MatchRecord"
  field :text, String
end
```

- `wire: true` promises the Rust type implements `serde::Serialize`, `serde::Deserialize`, and `schemars::JsonSchema`, allowing it in tool inputs and structured outputs.
- `field :name, Type` declares read-only record fields accessible from `.rbst` bodies (and exported to Sorbet by host `Rbi`).

### Shared Kernel Bindings (`jiff`)

`r2r-core` ships the shared `jiff` temporal binding in `lib/r2r_core/bindings/` (`jiff.rb`, `jiff_ref.rb`, and UI-safe `jiff_ui.rb`), backed by `VETTED_BINDING_CRATES = { "jiff" => "0.2" }`. Dialects resolve it via `R2rCore.shared_binding_path("jiff", ui: ...)` without duplicating the binding or leaving the vetted lockfile.

---

See also: [Architecture](architecture.md) · [Multi-Dialect Composition](compose.md) · [LSP & Dialect Authoring](lsp-and-dialects.md)
