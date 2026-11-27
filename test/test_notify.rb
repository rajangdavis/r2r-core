# frozen_string_literal: true

require "minitest/autorun"
require "r2r_core"

# Two toy dialects install the one Notify with their own env prefix, CompileError and file_of.
module NotifyOne
  class CompileError < R2rCore::CompileError; end
  def self.file_of(_node) = "one.rb"
  R2rCore.install(self, :notify, prefix: "NOTIFY_ONE")
end

module NotifyTwo
  class CompileError < R2rCore::CompileError; end
  def self.file_of(_node) = nil
  R2rCore.install(self, :notify, prefix: "NOTIFY_TWO")
end

class TestNotify < Minitest::Test
  Loc = Struct.new(:start_line, :start_column)
  Node = Struct.new(:location)

  def node = Node.new(Loc.new(3, 4))

  def teardown
    NotifyOne::Notify.reset!
    NotifyTwo::Notify.reset!
  end

  def test_add_uses_the_dialects_file_of_and_falls_back_to_the_path
    NotifyOne::Notify.add("p.rb", node, "N-BINDING", "m")
    NotifyTwo::Notify.add("p.rb", node, "N-BINDING", "m")
    assert_equal ["one.rb", 3, 5], NotifyOne::Notify.notes.first.to_a.values_at(2, 3, 4)
    assert_equal "p.rb", NotifyTwo::Notify.notes.first.path
  end

  def test_each_prefix_gates_only_its_own_dialect
    NotifyOne::Notify.add("p.rb", node, "N-BINDING", "m")
    NotifyTwo::Notify.add("p.rb", node, "N-BINDING", "m")
    env = { "NOTIFY_ONE_NOTICE" => "none" }
    assert_empty NotifyOne::Notify.visible(env)
    assert_equal 1, NotifyTwo::Notify.visible(env).size
    assert_equal 1, NotifyOne::Notify.visible({ "NOTIFY_TWO_NOTICE" => "none" }).size
  end

  def test_warning_and_notice_gates_are_separate
    NotifyOne::Notify.add("p.rb", node, "W-STR-CAPITALIZE", "w")
    NotifyOne::Notify.add("p.rb", node, "N-BINDING", "n")
    assert_equal ["N-BINDING"], NotifyOne::Notify.visible({ "NOTIFY_ONE_WARN" => "none" }).map(&:code)
  end

  def test_unknown_code_in_a_gate_raises_the_dialects_compile_error
    assert_raises(NotifyOne::CompileError) { NotifyOne::Notify.visible({ "NOTIFY_ONE_WARN" => "W-NOPE" }) }
    assert_raises(NotifyTwo::CompileError) { NotifyTwo::Notify.visible({ "NOTIFY_TWO_NOTICE" => "N-NOPE" }) }
  end

  def test_notes_convert_to_diagnostics
    NotifyOne::Notify.add("p.rb", node, "W-STR-CAPITALIZE", "w")
    NotifyOne::Notify.add("p.rb", node, "N-BINDING", "n")
    diags = NotifyOne::Notify.diagnostics({})
    assert_equal 2, diags.size
    assert_equal [:warning, "W-STR-CAPITALIZE", "one.rb", 3, 5, "w"],
                 [diags[0].severity, diags[0].code, diags[0].path, diags[0].line, diags[0].col, diags[0].message]
    assert_equal [:notice, "N-BINDING"], [diags[1].severity, diags[1].code]
  end
end
