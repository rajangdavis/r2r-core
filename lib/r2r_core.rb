# frozen_string_literal: true

# The code the r2r Ruby DSL compilers (axum_dsl, rmcp_dsl, clap_dsl) share. Three kinds of file:
#
# - Plain modules (Suggest, CompositeTypes, RegexTranslate, Lsp::Position, and BindingDsl/Opaque in
#   r2r_core/binding_dsl, required on demand because it defines the top-level I32 and I64) that need nothing from
#   a dialect. A dialect aliases them where its own code names them: `AxumDsl::Suggest = R2rCore::Suggest`.
# - Body (r2r_core/body.rb): the Ruby-subset-to-Rust compiler of a `body do ... end` block, one copy. A dialect builds a
#   R2rCore::BodySurface (context built-ins, refusals, receiver handlers, its Diag/TypeNames/Notify host) and passes it
#   to R2rCore::Body.new(surface, ...); there is no subclass and no evaluation into the dialect.
# - Host-bound files (lib/r2r_core/host/*.rb: bindings, json_literal, lockfile, rbi, type_names) that name the
#   dialect's own constants (CompileError, Diag, Body, rstr, read ...). `R2rCore.install(AxumDsl, :bindings)` evaluates
#   one inside the dialect module, so those names resolve there, exactly as if the file lived in the dialect. Where
#   dialects differ the file reads a parameter: `install(host, :type_names, scalars: {...})` is seen by the file as
#   R2R_PARAMS[:type_names]. R2R_HOST is the dialect module itself.
module R2rCore
  VERSION = "0.1.0"

  HOST_DIR = File.join(__dir__, "r2r_core", "host").freeze
  SHARED_BINDINGS_DIR = File.join(__dir__, "r2r_core", "bindings").freeze
  VETTED_BINDING_CRATES = { "jiff" => "0.2" }.freeze

  def self.shared_binding_path(name, ui: false)
    if ui
      ui_path = File.join(SHARED_BINDINGS_DIR, "#{name}_ui.rb")
      return ui_path if File.file?(ui_path)
    end
    path = File.join(SHARED_BINDINGS_DIR, "#{name}.rb")
    File.file?(path) ? path : nil
  end

  def self.vetted_binding_crate?(name, version = nil)
    key = name.to_s
    return false unless VETTED_BINDING_CRATES.key?(key)

    version.nil? || VETTED_BINDING_CRATES[key] == version.to_s
  end

  def self.install(host, name, **params)
    path = File.join(HOST_DIR, "#{name}.rb")
    unless File.file?(path)
      known = Dir.children(HOST_DIR).map { |f| File.basename(f, ".rb") }.sort.join(", ")
      raise ArgumentError, "no host-bound file named #{name.inspect} (have: #{known})"
    end

    host.const_set(:R2R_HOST, host) unless host.const_defined?(:R2R_HOST, false)
    host.const_set(:R2R_PARAMS, {}) unless host.const_defined?(:R2R_PARAMS, false)
    host::R2R_PARAMS[name.to_sym] = params.freeze
    host.module_eval(File.read(path, encoding: "UTF-8"), path, 1)
    host
  end
end

require_relative "r2r_core/rust_snippets"
require_relative "r2r_core/types"
require_relative "r2r_core/toolchain"
require_relative "r2r_core/layout"
require_relative "r2r_core/suggest"
require_relative "r2r_core/composite_types"
require_relative "r2r_core/regex_translate"
require_relative "r2r_core/lsp/position"
require_relative "r2r_core/lsp/uri"
require_relative "r2r_core/lsp/diagnostics"
require_relative "r2r_core/diagnostic"
require_relative "r2r_core/diag"
require_relative "r2r_core/body_surface"
require_relative "r2r_core/body"
require_relative "r2r_core/body_rescue"
require_relative "r2r_core/verbs"
require_relative "r2r_core/decl_header"
require_relative "r2r_core/incr"
require_relative "r2r_core/wire"
require_relative "r2r_core/settings"
require_relative "r2r_core/dialects"
require_relative "r2r_core/dialects/catalog"
require_relative "r2r_core/exposed"
require_relative "r2r_core/shapes"
require_relative "r2r_core/main_fn"
require_relative "r2r_core/compose"
require_relative "r2r_core/lsp/client"
require_relative "r2r_core/lsp/server"
require_relative "r2r_core/lsp/session"
require_relative "r2r_core/lsp/forwarder"
