# Possible ideas

Kernel possibilities, not planned work. Nothing here is needed today.

## Explicit build-time evaluation

Working name `at_build`. Code that runs while building, not at run time, marked explicitly so it is
always clear how a piece of code is evaluated. No access by default: no files, network or clock.
Any access is a grant declared up front in the compose file, the way Docker compose and BuildKit
declare what a build may reach.

## A meta-DSL for defining DSLs

A declarative dialect that defines the keywords of other DSLs. Editor support (LSP, types) ships
from the start, so defined keywords never become opaque to the editor the way macros often are.

## youki / libcontainer as a runtime

youki (libcontainer) is an OCI container runtime in Rust (Linux only, Apache-2.0). A possible
runtime for "containers as contexts" in the r2r uv-like CLI. Not for sandboxing build-time
evaluation: evaluating a kernel subset needs no OS sandbox. Adding it would be a new dependency.

## Structured concurrency

No raw threads, mutexes or channels in the DSL. Parts to weigh one at a time:
- a block whose statements must be independent, compiled to `join!` (concurrent awaits, for example two
  queries in one request);
- a parallel `each`/`map` for CPU-bound work (rayon would be a new dependency);
- the kernel owns the keywords and refuses shared mutable state with a pointing error; each dialect picks
  the runtime behind them (tokio for axum and rmcp, threads for clap, gpui's background executor).

## Performance notices

Fixed analysis over the kernel IR (not the Rust), reported like errors: file:line in the DSL source and
a suggested rewrite. Parts to weigh one at a time:
- growth facts per body: loop nesting times operation cost (`include?` in a loop -> a set, `find` in a
  loop -> a map built once);
- database calls inside a loop (N+1) -> one batched query or a join;
- repeated work: string `+=` in a loop, `sort.first` -> `min`, clones in loops, collections built only to
  be iterated once;
- rewrites the compiler can prove keep behaviour (order: Ruby hashes keep insertion order) may be applied
  by the compiler itself, derived and traceable; the rest stay suggestions;
- confirming a suggestion by counting instructions rather than wall time (a new tool).
Static analysis gives growth, not speed: a set is slower than an array for five items.

## Escape hatches

The goal: very high quality Rust from really dumb Ruby syntax, without taking away the ability to tune
an algorithm in Rust. Parts:
- bindings to hand-written Rust (exist today);
- optimizations the compiler applies to its own output (see Performance notices);
- tweaking and annotating the emitted Rust in the editor, with the tweaks marked so the compiler keeps
  them or reports when they no longer apply.

## Shared time type

Owner 2026-11-17: "a shared time mechanism would be insanely valuable especially if we have fullstack apps
where the server and front end need shared data types". A kernel-owned time type, one of the shared wire
shapes (the "wire = shared types" idea, 2026-11-16: kernel-owned shapes checked against each dialect's own
args), so a server `:time` field and a gpui or web front end agree on encoding and methods (`iso8601`,
`to_ms`, comparison). A shared vetted `jiff` binding (`lib/r2r_core/bindings/jiff*.rb`, `VETTED_BINDING_CRATES = { "jiff" => "0.2" }`,
and the `jiff_dsl` dialect) now ships for cross-dialect time values; promoting a built-in `:time` scalar into the
kernel wire format remains open (today `:time` stays in `axum_dsl`, with its emitted helpers in `axum_dsl/lib/axum_dsl/emit.rb`).
