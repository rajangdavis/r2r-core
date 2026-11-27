# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "r2r_core"

# The kernel diagnostics as an editor sees them (R2rCore::Lsp::Diagnostics): LSP Diagnostics and CodeActions.
class TestLspDiagnostics < Minitest::Test
  D = R2rCore::Diagnostic
  A = R2rCore::Lsp::Diagnostics
  U = R2rCore::Lsp::Uri

  SRC = "serve :deamon, :x\n"

  def token_diag
    node = Prism.parse(SRC).value.statements.body.first.arguments.arguments.first
    D.at("a.rb", SRC, node, code: "E-X", message: "no part `deamon`",
         fixes: D.suggest_fixes(SRC, node, %w[daemon], prefix: ":"),
         related: [{ path: "a.rb", line: 1, col: 1, message: "`daemon` is declared" }])
  end

  def test_a_diagnostic_becomes_the_editors_shape
    d = token_diag
    lsp = A.to_lsp(d, source: SRC, name: "clap_dsl")
    assert_equal({ start: { line: 0, character: 6 }, end: { line: 0, character: 13 } }, lsp[:range])
    assert_equal [1, "clap_dsl", "E-X", "no part `deamon`"], lsp.values_at(:severity, :source, :code, :message)
    assert_equal "`daemon` is declared", lsp[:relatedInformation].first[:message]
  end

  def test_the_adapter_is_the_diagnostics_own_rendering_with_the_name
    d = token_diag
    assert_equal d.to_lsp(SRC).merge(source: "x"), A.to_lsp(d, source: SRC, name: "x")
  end

  # The kernel counts characters; LSP counts UTF-16 code units, so a character outside the BMP is two.
  def test_columns_are_utf16_at_the_edges
    src = "\u{1F389} serve :deamon\n"
    d = D.new(path: "a.rb", line: 1, col: 3, end_line: 1, end_col: 10, code: "E-X", message: "m")
    assert_equal({ start: { line: 0, character: 3 }, end: { line: 0, character: 10 } }, A.to_lsp(d, source: src)[:range])
  end

  def test_a_fix_becomes_a_quick_fix
    d = token_diag
    shown = A.to_lsp(d, source: SRC)
    actions = A.code_actions(d, uri: "file:///a.rb", source: SRC, shown: shown)
    assert_equal 1, actions.size
    action = actions.first
    assert_equal ["quickfix", true, "rename to `daemon`"], action.values_at(:kind, :isPreferred, :title)
    assert_equal [shown], action[:diagnostics]
    assert_equal [{ range: { start: { line: 0, character: 6 }, end: { line: 0, character: 13 } }, newText: ":daemon" }],
                 action[:edit][:changes]["file:///a.rb"]
  end

  def test_overlap_decides_whether_a_fix_is_offered
    range = { start: { line: 0, character: 6 }, end: { line: 0, character: 13 } }
    assert A.overlaps?(range, { start: { line: 0, character: 0 }, end: { line: 0, character: 6 } })
    refute A.overlaps?(range, { start: { line: 0, character: 0 }, end: { line: 0, character: 5 } })
    assert A.overlaps?(range, nil), "a request with no range gets every fix"
    assert A.overlaps?(range, { "start" => { "line" => 0, "character" => 12 }, "end" => { "line" => 0, "character" => 20 } })
  end

  def test_a_compile_errors_diagnostics_are_grouped_by_file
    Dir.mktmpdir do |dir|
      other = File.join(dir, "b.rb")
      File.write(other, "x :y\n")
      own = D.new(path: "a.rbst", line: 1, col: 1, end_line: 1, end_col: 6, code: "E-A", message: "a")
      foreign = D.new(path: other, line: 1, col: 1, end_line: 1, end_col: 2, code: "E-B", message: "b")
      error = R2rCore::CompileError.new("boom", diagnostics: [own, foreign])
      groups = A.of_error(error, uri: "file:///a.rbst", path: "a.rbst", sources: { "a.rbst" => "serve\n" })
      assert_equal ["file:///a.rbst", U.of(other)].sort, groups.keys.sort
      assert_equal ["E-A"], groups["file:///a.rbst"].map { |d| d[:code] }
      assert_equal [{ start: { line: 0, character: 0 }, end: { line: 0, character: 5 } }],
                   groups["file:///a.rbst"].map { |d| d[:range] }
      assert_equal "b", groups[U.of(other)].first[:message]
    end
  end

  # A dialect reader reports 1-based byte columns; the adapter converts them at the edge.
  def test_a_positional_diagnostic_counts_byte_columns
    lsp = A.from_position(text: "  serve :deamon", line: 1, col: 9, end_col: 16, severity: 1,
                          source: "rmcp_dsl", message: "m", code: "E-READER")
    assert_equal({ start: { line: 0, character: 8 }, end: { line: 0, character: 15 } }, lsp[:range])
    assert_equal ["E-READER", "rmcp_dsl", "m"], lsp.values_at(:code, :source, :message)
    refute lsp.key?(:data)
  end

  def test_file_uris_round_trip
    path = "/tmp/a b/\u00fc.rbst"
    uri = U.of(path)
    assert uri.start_with?("file:///tmp/a%20b/"), uri
    assert_equal path, U.to_path(uri)
  end
end
