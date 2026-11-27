# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "json"
require "tmpdir"
require "r2r_core"

# The kernel's error object (R2rCore::Diagnostic), on its own and through a composition's errors.
class TestDiagnostic < Minitest::Test
  D = R2rCore::Diagnostic
  SRC = "compose :app do\n  serve :deamon\nend\n"

  def test_carets_cover_the_token
    d = D.at("app.rbst", SRC, 2, code: "E-X", message: "no part")
    assert_equal [2, 3, 2, 16], [d.line, d.col, d.end_line, d.end_col]
    text = d.to_text(SRC)
    assert_includes text, "error[E-X]: no part"
    assert_includes text, "--> app.rbst:2:3"
    assert_includes text, " 2 | #{SRC.lines[1].chomp}"
    assert_includes text, "|   #{'^' * 13}"
  end

  def test_columns_count_characters_not_bytes
    src = "x = \"héé\"; serve :deamon\n"
    token = Prism.parse(src).value.statements.body.last.arguments.arguments.first
    d = D.at("a.rb", src, token, code: "E-X", message: "m")
    assert_equal 18, d.col
    assert_equal 25, d.end_col
    carets = d.to_text(src).lines.last
    assert_equal "#{' ' * 17}#{'^' * 7}", carets.sub(/\A\s*\| /, "").chomp
  end

  def test_a_fix_shows_the_edited_line
    src = "serve :deamon, :x\n"
    token = Prism.parse(src).value.statements.body.first.arguments.arguments.first
    fixes = D.suggest_fixes(src, token, %w[daemon other], prefix: ":")
    d = D.at("a.rb", src, token, code: "E-X", message: "m", fixes: fixes)
    text = d.to_text(src)
    assert_includes text, "= fix: serve :daemon, :x"
    assert_includes text, "= fix: serve :other, :x"
  end

  def test_notes_and_no_fix_case
    d = D.at("a.rb", SRC, 2, code: "E-X", message: "m", related: [{ path: "a.rb", line: 1, col: 1, message: "`daemon` is declared" }])
    text = d.to_text(SRC)
    assert_includes text, "= note: `daemon` is declared at a.rb:1"
    refute_includes text, "= fix:"
  end

  def test_to_h_and_json
    d = D.at("a.rb", SRC, 2, code: "E-X", message: "m")
    assert_equal "E-X", d.to_h[:code]
    assert_equal :error, d.to_h[:severity]
    j = JSON.parse(d.to_json)
    assert_equal ["a.rb", 2, "E-X", "error"], j.values_at("path", "line", "code", "severity")
    assert_raises(ArgumentError) { D.new(code: "E", message: "m", severity: :fatal) }
  end

  # Through a composition.
  APP = <<~RB
    compose :app do
      part :daemon, dsl: :srv
      output :binary do
        serve :deamon
      end
    end
  RB

  def with_composition(text)
    Dir.mktmpdir do |dir|
      R2rCore::Dialects.instance_variable_get(:@registry).clear
      entry = R2rCore::Dialects::Entry.new(fn: "run", async: true, attribute: "#[tokio::main]", serves: true)
      R2rCore::Dialects.register(root: :srv, name: "fake-srv", build: ->(*, **) { true }, entry: entry,
                                 part: ->(_f) { R2rCore::Dialects::Part.new(source: "// s\n", files: {}, deps: {}, dev_deps: {}, profile: nil, auditable: nil) })
      File.write(File.join(dir, "daemon.rbst"), "srv \"d\"\n")
      path = File.join(dir, "app.rbst")
      File.write(path, text)
      error = begin
        R2rCore::Compose.read(path)
      rescue R2rCore::Compose::Error => e
        e
      end
      yield error
    end
  end

  def test_an_unknown_part_has_a_code_a_fix_and_a_note
    with_composition(APP) do |e|
      assert_kind_of R2rCore::Compose::Error, e
      assert_equal "E-COMPOSE-UNKNOWN-PART", e.diagnostic.code
      assert_includes e.message, "error[E-COMPOSE-UNKNOWN-PART]"
      assert_match(/app\.rbst:4:11\n/, e.message)
      assert_includes e.message, "= fix: serve :daemon"
      assert_match(/= note: `daemon` is declared at .*app\.rbst:2/, e.message)
    end
  end

  def test_an_error_without_a_fix
    with_composition(APP.sub("serve :deamon", "frobnicate")) do |e|
      assert_equal "E-COMPOSE-UNKNOWN-STATEMENT", e.diagnostic.code
      assert_includes e.message, "unknown statement `frobnicate`"
      refute_includes e.message, "= fix:"
    end
  end
end
