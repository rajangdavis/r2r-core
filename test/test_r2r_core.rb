# frozen_string_literal: true

require "minitest/autorun"
require "prism"
require "r2r_core"
require "r2r_core/binding_dsl"

# The core loads on its own, and the host-bound files install into a toy dialect that supplies only what they name.
module ToyDsl
  class CompileError < R2rCore::CompileError; end

  def self.rstr(str) = "\"#{str}\""
  def self.canon(path) = path
  SOURCE_FILES = {}.compare_by_identity

  module Body
    OPT = {}.freeze
    OPT_OF = {}.freeze
  end
  module Lsp
    Sources = {}.freeze
  end
  module Diag
    def nodename(node) = node.class.name.split("::").last
    def bad(_node, msg) = raise(CompileError, msg)
  end
  SNAKE = /\A[a-z][a-z0-9_]*\z/
  RUST_KW = [].freeze
  CAMEL = /\A[A-Z]\w*\z/

  Suggest = R2rCore::Suggest
  CompositeTypes = R2rCore::CompositeTypes
  Opaque = R2rCore::Opaque
  BindingDsl = R2rCore::BindingDsl
  RegexTranslate = R2rCore::RegexTranslate
  R2rCore.install(self, :json_literal)
  R2rCore.install(self, :lockfile)
  R2rCore.install(self, :bindings)
  R2rCore.install(self, :type_names, scalars: { time: "Time" }, struct_fields: { "upload" => "Upload" })
end

class TestR2rCore < Minitest::Test
  def test_plain_modules
    assert_equal "colour", R2rCore::Suggest.nearest("color", %w[colour size])
    assert_equal 3, R2rCore::Lsp::Position.to_lsp("a\u{1F600}b", 6)
  end

  def test_install_unknown_name_is_refused
    assert_raises(ArgumentError) { R2rCore.install(Module.new, :nope) }
  end

  def test_json_literal_uses_the_dialect_rstr
    assert_equal "{\"a\": [\"b\", null]}", ToyDsl::JsonLiteral.rust({ "a" => ["b", nil] })
  end

  def test_lockfile_errors_are_the_dialects
    assert_raises(ToyDsl::CompileError) { ToyDsl::Lockfile.parse("[[package]]\nbogus = \"x\"\n") }
  end

  def test_type_names_take_the_dialects_parameters
    assert_equal "Time", ToyDsl::TypeNames.display(:time)
    assert_equal :"struct:Upload", ToyDsl::TypeNames.field_symbol({ "type" => "upload" })
  end

  def test_bindings_name_the_dialects_opaque
    err = assert_raises(ToyDsl::CompileError) do
      ToyDsl::Bindings::Parser.new("x", "x.rb").send(:opaque, Prism.parse("class A < B; end").value.statements.body[0], nil)
    end
    assert_includes err.message, "class Name < ToyDsl::Opaque"
  end
end
