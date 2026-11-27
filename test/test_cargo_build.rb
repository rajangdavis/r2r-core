# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "tmpdir"
require "stringio"
require "r2r_core"

# The shared cargo_build file installed into two toy dialects: each keeps its own map name, message prefix
# and CompileError, and a dialect can redefine `subcommand`.
class TestCargoBuildHost < Minitest::Test
  module Alpha
    class CompileError < R2rCore::CompileError; end
  end
  module Beta
    class CompileError < R2rCore::CompileError; end
  end
  R2rCore.install(Alpha, :cargo_build, name: "alpha_dsl")
  R2rCore.install(Beta, :cargo_build, name: "beta_dsl")
  module Beta::CargoBuild
    module_function

    def subcommand(name, _release) = ["wrapped", name]
  end

  def test_map_name_is_the_dialects_own
    assert_equal "alpha_dsl.map.json", Alpha::CargoBuild::MAP
    assert_equal "beta_dsl.map.json", Beta::CargoBuild::MAP
  end

  def test_subcommand_default_and_override
    assert_equal ["build"], Alpha::CargoBuild.subcommand("build", true)
    assert_equal %w[wrapped build], Beta::CargoBuild.subcommand("build", false)
  end

  def test_missing_cargo_raises_the_dialects_error_with_its_prefix
    Dir.mktmpdir do |dir|
      old = ENV["PATH"]
      ENV["PATH"] = dir
      begin
        err = assert_raises(Alpha::CompileError) { Alpha::CargoBuild.run(dir, io: StringIO.new) }
        assert_match(/\Aalpha_dsl: cargo not found/, err.message)
        assert_raises(Beta::CompileError) { Beta::CargoBuild.run(dir, io: StringIO.new) }
      ensure
        ENV["PATH"] = old
      end
    end
  end

  def test_report_translates_a_span_through_the_map
    map = { "source" => "x.rb", "ranges" => [{ "from" => 3, "to" => 5, "dsl_line" => 9, "what" => "a tool" }] }
    line = JSON.generate("reason" => "compiler-message",
                         "message" => { "level" => "error", "message" => "boom", "code" => { "code" => "E0382" },
                                        "spans" => [{ "is_primary" => true, "file_name" => "src/main.rs", "line_start" => 4 }] })
    io = StringIO.new
    Alpha::CargoBuild.report("#{line}\n", map, io)
    assert_match(/\Ax\.rb:9: error: boom \(in a tool; generated src\/main\.rs:4\); a value is moved/, io.string)
  end

  # A composed crate has one generated file per part: a range names its own file, and its own DSL file.
  def test_report_translates_a_span_in_a_part_module_to_that_parts_dsl_file
    map = { "source" => nil, "ranges" => [{ "from" => 3, "to" => 5, "dsl_line" => 9, "what" => "a tool", "file" => "src/daemon.rs", "dsl_file" => "d.rb" },
                                           { "from" => 3, "to" => 5, "dsl_line" => 2, "what" => "a command", "file" => "src/cli.rs", "dsl_file" => "c.rb" }] }
    spans = ->(file) { [{ "is_primary" => true, "file_name" => file, "line_start" => 4 }] }
    out = %w[src/cli.rs src/daemon.rs src/main.rs src/other.rs].to_h do |file|
      io = StringIO.new
      msg = { "reason" => "compiler-message", "message" => { "level" => "error", "message" => "boom", "spans" => spans.call(file) } }
      Alpha::CargoBuild.report("#{JSON.generate(msg)}\n", map, io)
      [file, io.string]
    end
    assert_match(/\Ac\.rb:2: error: boom \(in a command; generated src\/cli\.rs:4\)/, out["src/cli.rs"])
    assert_match(/\Ad\.rb:9: error: boom \(in a tool; generated src\/daemon\.rs:4\)/, out["src/daemon.rs"])
    assert_empty out["src/main.rs"]
    assert_empty out["src/other.rs"]
  end

  def test_diagnostic_translates_rustc_json_to_r2r_diagnostic
    map = { "source" => "x.rb", "ranges" => [{ "from" => 3, "to" => 5, "dsl_line" => 9, "what" => "a tool" }] }
    line = JSON.generate("reason" => "compiler-message",
                         "message" => { "level" => "error", "message" => "boom", "code" => { "code" => "E0382" },
                                        "spans" => [{ "is_primary" => true, "file_name" => "src/main.rs", "line_start" => 4 }] })
    d = Alpha::CargoBuild.diagnostic(line, map)
    assert_instance_of R2rCore::Diagnostic, d
    assert_equal [:error, "E0382", "x.rb", 9], [d.severity, d.code, d.path, d.line]
    assert_includes d.message, "in a tool"
    assert_includes d.message, "value is moved"
    warn_line = JSON.generate("reason" => "compiler-message",
                              "message" => { "level" => "warning", "message" => "unused",
                                             "spans" => [{ "is_primary" => true, "file_name" => "src/other.rs", "line_start" => 12, "column_start" => 3 }] })
    w = Alpha::CargoBuild.diagnostic(warn_line, map)
    assert_equal [:warning, "E-RUSTC", "src/other.rs", 12, 3], [w.severity, w.code, w.path, w.line, w.col]
    assert_nil Alpha::CargoBuild.diagnostic(JSON.generate("reason" => "build-finished"), map)
  end
end
