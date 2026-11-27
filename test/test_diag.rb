# frozen_string_literal: true

require "minitest/autorun"
require "prism"
require "tmpdir"
require "r2r_core"
require "r2r_core/binding_dsl"

# R2rCore::CompileError and R2rCore::Diag: the error every dialect's reader raises.
class TestDiag < Minitest::Test
  class Host
    include R2rCore::Diag
    def diag_file(_nd) = "app.rbst"
    def diag_code = "E-AREA"
  end

  def statement(src, index = 0) = Prism.parse(src).value.statements.body[index]

  def error_for(src, **opts)
    stmt = statement(src)
    assert_raises(R2rCore::CompileError) { Host.new.bad(stmt, "no such thing", **opts) }
  end

  def test_a_plain_message_is_one_diagnostic_with_no_path_or_code
    e = R2rCore::CompileError.new("clap_dsl: cargo not found on PATH")
    assert_equal "clap_dsl: cargo not found on PATH", e.message
    assert_equal [], e.suggestions
    d = e.diagnostics.first
    assert_equal 1, e.diagnostics.size
    assert_nil d.path
    assert_nil d.code
    assert_equal "error: clap_dsl: cargo not found on PATH", e.render
  end

  def test_bad_keeps_the_old_message_and_adds_a_diagnostic
    e = error_for("cli \"x\"\nfoo :bar\n", code: "E-TEST")
    assert_equal "app.rbst:1:1: no such thing", e.message
    d = e.diagnostics.first
    assert_equal ["app.rbst", "E-TEST", "no such thing"], [d.path, d.code, d.message]
    assert_equal [1, 1, 1, 4], [d.line, d.col, d.end_line, d.end_col]
    assert_empty d.fixes
  end

  def test_bad_without_a_code_carries_the_modules_diag_code
    assert_equal "E-AREA", error_for("foo :bar\n").diagnostics.first.code
  end

  def test_the_span_is_the_first_token_in_characters
    src = "x = \"héé\"; serve :deamon\n"
    arg = Prism.parse(src).value.statements.body.last.arguments.arguments.first
    e = assert_raises(R2rCore::CompileError) { Host.new.bad(arg, "m", code: "E-X") }
    d = e.diagnostics.first
    assert_equal [1, 18, 1, 25], [d.line, d.col, d.end_line, d.end_col]
    assert_equal "app.rbst:1:20: m", e.message # the message column stays a byte column, as it was
  end

  def test_with_no_token_the_span_is_the_rest_of_the_line
    d = error_for("(1 + 2)\n").diagnostics.first
    assert_equal [1, 1, 1, 8], [d.line, d.col, d.end_line, d.end_col]
  end

  def test_fixes_replace_the_word_when_it_is_in_the_statement
    e = error_for("serve :deamon, :x\n", word: "deamon", from: %w[daemon indexer])
    assert_equal ["daemon"], e.suggestions
    assert_includes e.message, "; did you mean `daemon`?"
    f = e.diagnostics.first.fixes
    assert_equal [{ line: 1, col: 8, end_line: 1, end_col: 14, replacement: "daemon", label: "rename to `daemon`" }], f
  end

  def test_fixes_take_a_symbol_word_and_match_whole_words_only
    e = error_for("serve_all :serve\n", word: :serve, from: %w[server indexer])
    f = e.diagnostics.first.fixes
    assert_equal [{ line: 1, col: 12, end_line: 1, end_col: 17, replacement: "server", label: "rename to `server`" }], f
  end

  def test_no_fixes_when_the_word_is_not_in_the_statement
    e = error_for("serve :other\n", word: "deamon", from: %w[daemon indexer])
    assert_includes e.message, "did you mean `daemon`"
    assert_empty e.diagnostics.first.fixes
  end

  def test_render_shows_the_source_when_the_file_exists
    Dir.mktmpdir do |dir|
      path = File.join(dir, "a.rbst")
      File.write(path, "cli \"x\"\nfoo :bar\n")
      d = R2rCore::Diagnostic.at(path, File.read(path), 2, code: "E-T", message: "bad foo")
      text = R2rCore::CompileError.new("m", diagnostics: [d, d]).render
      assert_includes text, "error[E-T]: bad foo"
      assert_includes text, "--> #{path}:2:1"
      assert_includes text, "foo :bar"
      assert_includes text, "^"
      assert_includes text, "\n\n"
    end
  end

  def test_an_uncoded_diagnostic_has_no_brackets_and_no_lsp_code
    d = R2rCore::Diagnostic.new(message: "oops")
    assert_equal "error: oops", d.to_text
    refute d.to_lsp("").key?(:code)
    assert_nil d.to_h[:code]
  end
end

# An error from a shared kernel file carries the component's code, whatever area's Diag answers `bad`.
module CodedDsl
  CompileError = R2rCore::CompileError

  module Diag
    include R2rCore::Diag

    def diag_file(_node) = "t.rbst"
    def diag_code = "E-AREA"
  end

  module Notify
    def self.add(*) = nil
  end

  module Lsp
    Sources = {}.freeze
  end

  SNAKE = /\A[a-z][a-z0-9_]*\z/
  CAMEL = /\A[A-Z]\w*\z/
  RUST_KW = %w[fn let].freeze
  SOURCE_FILES = {}.compare_by_identity

  def self.esc(str) = str
  def self.rstr(str) = str.inspect
  def self.rchar(chr) = "'#{chr}'"
  def self.canon(path) = path

  Suggest = R2rCore::Suggest
  CompositeTypes = R2rCore::CompositeTypes
  Opaque = R2rCore::Opaque
  BindingDsl = R2rCore::BindingDsl
  Body = R2rCore::Body
  R2rCore.install(self, :type_names)
  R2rCore.install(self, :json_literal)
  R2rCore.install(self, :reader_common)
  R2rCore.install(self, :lockfile)
  R2rCore.install(self, :bindings)
end

class TestSharedFileCodes < Minitest::Test
  def test_a_body_error_has_the_body_code
    blk = Prism.parse("body do\n  request_id\nend").value.statements.body[0].block
    body = R2rCore::Body.new(R2rCore::BodySurface.build(host: CodedDsl), "t.rbst", { "fields" => [] }, [], {}, {}, "tool `t`")
    d = assert_raises(R2rCore::CompileError) { body.lower(blk) }.diagnostics.first
    assert_equal ["E-BODY", "t.rbst"], [d.code, d.path]
  end

  def test_a_binding_error_has_the_binding_code
    Dir.mktmpdir do |dir|
      path = File.join(dir, "x.rb")
      File.write(path, "module A\nend\nmodule B\nend\n")
      d = assert_raises(R2rCore::CompileError) { CodedDsl::Bindings::Parser.new("x", path).parse }.diagnostics.first
      assert_equal "E-BINDING", d.code
    end
  end

  class Reader
    include CodedDsl::Diag
    include CodedDsl::ReaderCommon
  end

  def test_a_json_literal_error_has_the_json_code
    node = Prism.parse("{ 1 => 2 }").value.statements.body[0]
    d = assert_raises(R2rCore::CompileError) { CodedDsl::JsonLiteral.value(node, Reader.new, what: "`meta:`") }.diagnostics.first
    assert_equal ["E-JSON", "t.rbst"], [d.code, d.path]
  end

  def test_a_missing_binding_file_has_the_env_code
    Dir.mktmpdir do |dir|
      e = assert_raises(R2rCore::CompileError) { CodedDsl::Bindings.load("nope", root: dir) }
      assert_equal ["E-ENV", nil], [e.diagnostics.first.code, e.diagnostics.first.path]
      assert_includes e.message, "no binding named nope"
    end
  end

  def test_a_lockfile_error_has_the_lock_code
    e = assert_raises(R2rCore::CompileError) { CodedDsl::Lockfile.parse("[[package]]\nbogus = \"x\"\n") }
    assert_equal "E-LOCK", e.diagnostics.first.code
  end

  def test_a_reader_error_has_the_reader_code
    node = Prism.parse("1").value.statements.body[0]
    d = assert_raises(R2rCore::CompileError) { Reader.new.call(node, :top) }.diagnostics.first
    assert_equal ["E-READER", "t.rbst"], [d.code, d.path]
  end
end
