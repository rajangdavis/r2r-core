# r2r-core

The code the r2r Ruby DSL compilers (axum_dsl, rmcp_dsl, clap_dsl) share, moved here from three identical copies. Plain modules (`Suggest`, `BindingDsl`/`Opaque`, `CompositeTypes`, `RegexTranslate`, `Lsp::Position`) are aliased by a dialect where its own code names them (`AxumDsl::Suggest = R2rCore::Suggest`). Files that name the dialect's own constants (`Bindings`, `JsonLiteral`, `Lockfile`, `Rbi`, `TypeNames`, in `lib/r2r_core/host/`) are installed into the dialect with `R2rCore.install(AxumDsl, :bindings)`, which evaluates the file inside the dialect module; where dialects differ they pass parameters (`install(AxumDsl, :type_names, scalars: {...})`, read by the file as `R2R_PARAMS`). No subclasses.

    make check-fast      # the Ruby tests
    gem build r2r-core.gemspec && gem install --no-document r2r-core-0.1.0.gem

A dialect depends on it with `spec.add_dependency "r2r-core"` and, in development, `gem "r2r-core", path: "../r2r-core"`.

AGPL-3.0-only.
