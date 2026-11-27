# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"
require "r2r_core"

# The registry rules, with a fake dialect registered here: no real dialect is loaded.
class TestDialects < Minitest::Test
  D = R2rCore::Dialects
  ENTRY = D::Entry.new(fn: "run", async: false, attribute: nil)

  def setup
    D.instance_variable_get(:@registry).clear
    @dir = Dir.mktmpdir
  end

  def teardown = FileUtils.remove_entry(@dir)

  def file(text)
    path = File.join(@dir, "x.rb")
    File.write(path, text)
    path
  end

  def fake(root) = D.register(root: root, name: "fake-#{root}", build: ->(*, **) { true }, entry: ENTRY)

  def test_finds_the_dialect_by_root_keyword
    fake(:widget)
    fake(:gadget)
    assert_equal "fake-widget", D.for_file(file("# typed: true\nwidget \"a\" do\n  x 1\nend\n")).name
    assert_equal "fake-gadget", D.for_file(file("gadget \"b\"\n")).name
  end

  def test_unknown_root_lists_the_registered_ones
    fake(:widget)
    e = assert_raises(D::Error) { D.for_file(file("thing \"a\"\n")) }
    assert_includes e.message, "`thing`"
    assert_includes e.message, "`widget` (fake-widget)"
  end

  def test_two_roots_are_refused
    fake(:widget)
    fake(:gadget)
    e = assert_raises(D::Error) { D.for_file(file("widget \"a\"\ngadget \"b\"\n")) }
    assert_includes e.message, "more than one root keyword"
  end

  def test_no_top_level_call_is_refused
    fake(:widget)
    assert_raises(D::Error) { D.for_file(file("# only a comment\n")) }
  end

  def test_double_register_is_refused
    fake(:widget)
    e = assert_raises(D::Error) { fake(:widget) }
    assert_includes e.message, "already registered"
  end

  def test_the_entry_is_kept
    entry = D::Entry.new(fn: "serve", async: true, attribute: "#[tokio::main]")
    D.register(root: :widget, name: "w", build: ->(*, **) { true }, entry: entry)
    assert_equal entry, D.for_file(file("widget \"a\"\n")).entry
  end

  def test_an_entry_is_required
    assert_raises(ArgumentError) { D.register(root: :widget, name: "w", build: ->(*, **) { true }) }
  end

  def test_the_build_callable_is_kept
    called = nil
    D.register(root: :widget, name: "w", build: ->(f, out:, emit_only:, release:) { called = [f, out, emit_only, release] }, entry: ENTRY)
    D.for_file(file("widget \"a\"\n")).build.call("f", out: "o", emit_only: true, release: false)
    assert_equal ["f", "o", true, false], called
  end
end
