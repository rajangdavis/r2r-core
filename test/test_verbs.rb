# frozen_string_literal: true

require_relative "test_body" # the toy dialect (ToyBodyDsl) and its surface

class TestVerbs < Minitest::Test
  I64_FIELDS = [{ "name" => "a", "type" => "i64" }, { "name" => "b", "type" => "i64" }].freeze

  def ctx = { surface: R2rCore::BodySurface.build(host: ToyBodyDsl), path: "t.rb", regexes: [], externs: {}, flags: {}, bindings: {} }

  def blk(src) = Prism.parse(src).value.statements.body[0].block

  def frame(**over)
    { slot: :tool, mode: :body, blk: blk("body do |a, b|\n  (a + b).to_s\nend"), label: "tool `add`",
      input: { "fields" => I64_FIELDS } }.merge(over)
  end

  def test_a_body_frame_lowers_like_body_directly
    ir = R2rCore::Verbs.lower(ctx, frame)
    direct = R2rCore::Body.new(ctx[:surface], "t.rb", { "fields" => I64_FIELDS }, [], {}, {}, "tool `add`").lower(frame[:blk])
    assert_equal direct, ir
  end

  def test_a_helper_frame_takes_its_signature
    b = blk("helper do |x|\n  x\nend")
    ir = R2rCore::Verbs.lower(ctx, frame(slot: :helper, mode: :helper, blk: b, input: { "fields" => [] },
                                         sig: { names: ["x"], types: [:i64], ret: :i64, kw: [] }))
    assert_kind_of Hash, ir
  end

  def test_unknown_slot_and_mode_are_friendly_errors
    e = assert_raises(ArgumentError) { R2rCore::Verbs.lower(ctx, frame(slot: :nope)) }
    assert_match(/unknown body slot :nope \(have: tool/, e.message)
    e = assert_raises(ArgumentError) { R2rCore::Verbs.lower(ctx, frame(mode: :nope)) }
    assert_match(/unknown body mode :nope \(have: body, helper, def\)/, e.message)
  end

  def test_missing_pieces_are_named
    e = assert_raises(ArgumentError) { R2rCore::Verbs.lower(ctx.except(:flags), frame) }
    assert_match(/lacks flags/, e.message)
    e = assert_raises(ArgumentError) { R2rCore::Verbs.lower(ctx, frame(blk: nil)) }
    assert_match(/needs a block/, e.message)
    e = assert_raises(ArgumentError) { R2rCore::Verbs.lower(ctx, frame(mode: :helper)) }
    assert_match(/needs a sig/, e.message)
  end
end
