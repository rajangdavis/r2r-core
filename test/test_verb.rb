# frozen_string_literal: true

require "minitest/autorun"
require "prism"
require "r2r_core"

# R2rCore::Verb: one declared verb as a value (slot, header, frame) that lowers through Verbs.lower.
class TestVerb < Minitest::Test
  def frame(slot = :tool) = { slot: slot, mode: :body, blk: nil, input: { "fields" => [] } }

  def test_equal_and_frozen
    head = R2rCore::DeclHeader.of(:tool, Prism.parse("tool :go").value.statements.body[0], "go")
    a = R2rCore::Verb.new(slot: :tool, header: head, frame: frame)
    assert_equal a, R2rCore::Verb.new(slot: :tool, header: head, frame: frame)
    assert_predicate a, :frozen?
    assert_nil R2rCore::Verb.new(slot: :complete, header: nil, frame: frame(:complete)).header
  end

  def test_a_bad_slot_is_refused
    e = assert_raises(ArgumentError) { R2rCore::Verb.new(slot: :nope, header: nil, frame: frame(:nope)) }
    assert_match(/unknown verb slot :nope/, e.message)
    e = assert_raises(ArgumentError) { R2rCore::Verb.new(slot: :tool, header: nil, frame: frame(:prompt)) }
    assert_match(/differs from its frame's slot :prompt/, e.message)
  end

  def test_lower_delegates_to_verbs_lower
    ctx = { build: ->(f) { Struct.new(:f) { def lower(blk, out) = [f[:slot], blk, out] }.new(f) } }
    f = { slot: :tool, mode: :body, blk: Prism.parse("proc { 1 }").value.statements.body[0].block, input: {}, output: "Sum" }
    v = R2rCore::Verb.new(slot: :tool, header: nil, frame: f)
    assert_equal R2rCore::Verbs.lower(ctx, f), v.lower(ctx)
    assert_equal [:tool, f[:blk], "Sum"], v.lower(ctx)
  end
end
