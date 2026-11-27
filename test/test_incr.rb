# frozen_string_literal: true

require "minitest/autorun"
require "r2r_core"

# The article's toy: files that include files, and a word count of a file plus everything it includes.
class TestIncr < Minitest::Test
  def setup
    @db = R2rCore::Incr::Db.new
    @text = {}
  end

  def set(path, text) = @db.set_input([:text, path], text)

  def includes(path) = @db.query([:includes, path]) { @db.input([:text, path]).to_s.scan(/^include (\S+)$/).flatten }

  def own_words(path) = @db.query([:own_words, path]) { @db.input([:text, path]).to_s.lines.reject { |l| l.start_with?("include ") }.join.split.size }

  def total(path) = @db.query([:total, path]) { own_words(path) + includes(path).sum { |inc| total(inc) } }

  def count(kind, what) = @db.stats[kind][what]

  def test_a_query_is_computed_once_and_then_reused
    set("a", "one two three")
    assert_equal 3, total("a")
    assert_equal 3, total("a")
    assert_equal 1, count(:total, :computed)
  end

  def test_an_unrelated_input_change_reuses_everything
    set("a", "one two")
    set("b", "x")
    total("a")
    set("b", "x y z")
    assert_equal 2, total("a")
    assert_equal 1, count(:total, :computed)
    assert_equal 1, count(:own_words, :computed)
  end

  def test_setting_an_equal_value_does_not_bump_the_revision
    set("a", "one")
    revision = @db.revision
    set("a", "one")
    assert_equal revision, @db.revision
  end

  def test_a_change_propagates_through_includes
    set("a", "include b\nalpha")
    set("b", "include c\nbeta")
    set("c", "gamma delta")
    assert_equal 4, total("a")
    set("c", "gamma")
    assert_equal 3, total("a")
    assert_equal 6, count(:total, :computed), "c, b and a are recomputed once more: their counts all changed"
  end

  def test_early_cutoff_stops_propagation_when_the_recomputed_value_is_equal
    set("a", "include b\nalpha")
    set("b", "one two")
    assert_equal 3, total("a")
    before = @db.stats.transform_values(&:dup)
    set("b", "uno dos") # the text changed, the word count did not
    assert_equal 3, total("a")
    assert_equal 1, count(:own_words, :cutoff), "own_words(b) recomputed to the same 2"
    assert_equal 1, count(:includes, :cutoff), "includes(b) recomputed to the same list"
    assert_equal before[:total][:computed], count(:total, :computed), "no total is recomputed: the cutoff reached them"
  end

  def test_a_dependency_added_by_an_edit_is_tracked
    set("a", "alpha")
    set("b", "beta gamma")
    assert_equal 1, total("a")
    set("a", "alpha\ninclude b")
    assert_equal 3, total("a")
    set("b", "beta")
    assert_equal 2, total("a")
  end

  def test_a_missing_input_is_nil_until_it_is_set
    set("a", "include z\nalpha")
    assert_equal 1, total("a")
    set("z", "one two")
    assert_equal 3, total("a")
  end

  def test_a_cycle_is_an_error
    set("a", "include b")
    set("b", "include a")
    assert_raises(R2rCore::Incr::Cycle) { total("a") }
  end
end
