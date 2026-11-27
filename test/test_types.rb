# frozen_string_literal: true

require "minitest/autorun"
require "r2r_core"

class TestTypes < Minitest::Test
  T = R2rCore::Types

  def test_helper_scalars_are_types
    scalars = T::HELPER_TYPES.keys.reject { |k| k.to_s.end_with?("?") || k.to_s.end_with?("_list") }
    assert_equal T::TYPES.keys.sort, scalars.sort
  end

  def test_nilable_helper_types_mirror_plain_ones
    plain = T::HELPER_TYPES.keys.reject { |k| k.to_s.end_with?("?") }
    assert_equal plain.map { |k| :"#{k}?" }.sort, T::HELPER_TYPES.keys.select { |k| k.to_s.end_with?("?") }.sort
  end

  def test_identifier_patterns
    assert_match T::SNAKE, "a_b1"
    assert_match T::CAMEL, "AbC1"
    assert_match T::SEMVER, "1.2.3-rc.1"
    assert_includes T::RUST_KW, "fn"
  end
end
