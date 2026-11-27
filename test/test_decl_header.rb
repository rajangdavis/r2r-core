# frozen_string_literal: true

require "minitest/autorun"
require "prism"
require "r2r_core"

# R2rCore::DeclHeader is a value of one declaration node: equal for the same node, frozen, and built without a reader
# or any other declaration.
class TestDeclHeader < Minitest::Test
  def node(src) = Prism.parse(src).value.statements.body[0]

  def test_the_same_node_gives_equal_headers
    n = node("tool :go, params: :P")
    a = R2rCore::DeclHeader.of(:tool, n, "go", refs: { params: "P", output: nil })
    b = R2rCore::DeclHeader.of(:tool, n, "go", refs: { params: "P", output: nil })
    assert_equal a, b
    assert_equal({ params: "P" }, a.refs, "an absent reference is not kept")
    assert_predicate a, :frozen?
    assert_predicate a.fields, :frozen?
  end

  def test_the_span_is_the_calls_own_location
    h = R2rCore::DeclHeader.of(:params, node("\n\nparams :P"), "P")
    assert_equal [3, 0, 3, 9], h.span.to_h.values
  end

  def test_a_header_differs_when_the_declaration_does
    f = ->(t) { R2rCore::FieldHeader.new(name: "a", kind: "field", type: t, line: 1) }
    n = node("params :P")
    refute_equal R2rCore::DeclHeader.of(:params, n, "P", fields: [f.("i32")]), R2rCore::DeclHeader.of(:params, n, "P", fields: [f.("string")])
  end
end
