# frozen_string_literal: true

require_relative "lib/r2r_core"

Gem::Specification.new do |spec|
  spec.name = "r2r-core"
  spec.version = R2rCore::VERSION
  spec.authors = ["rajangdavis"]
  spec.email = ["rajangdavis@gmail.com"]

  spec.summary = "The code the r2r Ruby DSL compilers share: bindings, composite types, lockfile pinning, suggestions."
  spec.description = "The dialect-neutral core shared by axum_dsl, rmcp_dsl, clap_dsl, gpui_dsl, ratatui_dsl and " \
                     "jiff_dsl: plain modules a dialect aliases (Suggest, BindingDsl, CompositeTypes, RegexTranslate, " \
                     "Lsp::Position) and host-bound files (Bindings, JsonLiteral, Lockfile, Rbi, TypeNames) a " \
                     "dialect installs with parameters."
  spec.required_ruby_version = ">= 3.3"
  spec.license = "AGPL-3.0-only"
  spec.metadata["rubygems_mfa_required"] = "true"
  spec.files = Dir["{docs,exe,lib,rbi}/**/*", "README.md", "LICENSE*"].select { |f| File.file?(f) }
  spec.bindir = "exe"
  spec.executables = ["r2r"]
  spec.require_paths = ["lib"]
end
