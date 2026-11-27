# frozen_string_literal: true

require "minitest/autorun"
require "prism"
require "r2r_core"

# The shared body compiler takes a surface and nothing else from a dialect: a toy dialect supplies only what the
# surface's host module names (Diag, TypeNames, JsonLiteral, Notify, SNAKE, RUST_KW, rstr / esc / rchar).
module ToyBodyDsl
  class CompileError < StandardError; end

  module Diag
    def nodename(node) = node.class.name.split("::").last
    def bad(node, msg, word: nil, from: nil) = raise(CompileError, "#{@path}:#{node.location.start_line}: #{msg}")
  end

  module Notify
    def self.add(*) = nil
  end

  SNAKE = /\A[a-z][a-z0-9_]*\z/
  CAMEL = /\A[A-Z]\w*\z/
  RUST_KW = %w[fn let].freeze

  def self.esc(str) = str
  def self.rstr(str) = str.inspect
  def self.rchar(chr) = "'#{chr}'"
  def self.canon(path) = path
  def self.file_of(_node) = nil

  CompositeTypes = R2rCore::CompositeTypes
  Body = R2rCore::Body
  R2rCore.install(self, :type_names)
  R2rCore.install(self, :json_literal)
end

class TestBody < Minitest::Test
  I64_FIELDS = [{ "name" => "a", "type" => "i64" }, { "name" => "b", "type" => "i64" }].freeze

  def surface(**parts) = R2rCore::BodySurface.build(host: ToyBodyDsl, **parts)

  def lower(surface, src, fields: [], tool: nil)
    blk = Prism.parse(src).value.statements.body[0].block
    flags = {}
    body = R2rCore::Body.new(surface, "t.rb", { "fields" => fields }, [], {}, flags, tool)
    [body.lower(blk), flags]
  end

  def test_the_body_compiles_with_a_bare_surface
    ir, = lower(surface, "body do |a, b|\n  (a + b).to_s\nend", fields: I64_FIELDS)
    assert_match(/ck_add_i64\(a, b, /, ir["expr"])
    assert ir["fallible"]
  end

  def test_the_surface_is_a_frozen_value
    s = surface(context: { request_id: ["__ctx.id.to_string()", :string] })
    assert_predicate s, :frozen?
    assert_raises(FrozenError) { s.context[:other] = [] }
    assert_raises(FrozenError) { s.receivers["x"] = nil }
  end

  def test_the_allowed_methods_are_derived_from_the_context
    assert_equal R2rCore::Body::BASE_METHODS, surface.allowed_methods
    s = surface(context: { request_id: ["x", :string], cancelled?: ["y", :bool] })
    assert_equal R2rCore::Body::BASE_METHODS + %w[request_id cancelled?], s.allowed_methods
  end

  def test_a_context_builtin_is_read_only_when_the_surface_offers_it
    s = surface(context: { request_id: ["__ctx.id.to_string()", :string] })
    ir, = lower(s, "body do\n  request_id\nend", tool: "tool `t`")
    assert_equal "__ctx.id.to_string()", ir["expr"]
    assert ir["uses_context"]
    err = assert_raises(ToyBodyDsl::CompileError) { lower(surface, "body do\n  request_id\nend", tool: "tool `t`") }
    assert_includes err.message, "request_id"
  end

  def test_a_refused_builtin_gives_the_surface_text_as_a_statement_and_as_a_value
    s = surface(refused: { log: "no log here", text: "no text here" })
    err = assert_raises(ToyBodyDsl::CompileError) { lower(s, "body do\n  log(:info, \"x\")\n  \"ok\"\nend") }
    assert_includes err.message, "no log here"
    err = assert_raises(ToyBodyDsl::CompileError) { lower(s, "body do\n  text(\"x\")\nend") }
    assert_includes err.message, "no text here"
  end

  def test_a_receiver_handler_lowers_calls_on_its_name_and_records_where_it_was_registered
    s = surface(receivers: {
                  "srv" => proc do |body, node, _env|
                    body.flags["used"] = node.name.to_s
                    body.mark_fallible!
                    ["srv_call(#{body.fields.size})?", :string, true]
                  end
                })
    ir, flags = lower(s, "body do\n  srv.ping\nend", fields: [I64_FIELDS[0]])
    assert_equal "srv_call(1)?", ir["expr"]
    assert_equal "ping", flags["used"]
    assert ir["fallible"]
    assert_match(/test_body\.rb:\d+\z/, s.receivers.fetch("srv").origin)
    assert_match(/test_body\.rb:\d+/, s.origin)
  end

  def test_a_call_handler_lowers_a_bare_name_and_records_where_it_was_registered
    s = surface(calls: { greet: R2rCore::BodySurface.handler { |body, node, _env| ["greet(#{body.call_args(node).size})", :string, true] } })
    ir, = lower(s, "body do\n  greet(1, 2)\nend")
    assert_equal "greet(2)", ir["expr"]
    assert_match(/test_body\.rb:\d+\z/, s.calls.fetch(:greet).origin)
    assert_predicate s.calls, :frozen?
    err = assert_raises(ToyBodyDsl::CompileError) { lower(surface, "body do\n  greet(1)\nend") }
    assert_includes err.message, "greet"
  end

  def test_a_statement_handler_lowers_a_bare_statement_and_names_itself_in_the_statement_list
    s = surface(statements: { note: proc { |_body, _node, _env| ["note();"] } })
    ir, = lower(s, "body do\n  note(1)\n  \"ok\"\nend")
    assert_includes ir["locals"].join, "note();"
    assert_match(/test_body\.rb:\d+\z/, s.statements.fetch(:note).origin)
    err = assert_raises(ToyBodyDsl::CompileError) { lower(s, "body do\n  note(1)\nend") }
    assert_includes err.message, "`note` is a statement, not a value"
    err = assert_raises(ToyBodyDsl::CompileError) { lower(s, "body do\n  1\n  \"ok\"\nend") }
    assert_includes err.message, "a guard clause, `note(...)` or `.each { ... }`"
    err = assert_raises(ToyBodyDsl::CompileError) { lower(surface, "body do\n  1\n  \"ok\"\nend") }
    assert_includes err.message, "a guard clause or `.each { ... }`"
  end

  ITEM = { "name" => "Item", "fields" => [{ "name" => "x", "type" => "i64" }] }.freeze

  def values_surface(**parts)
    surface(calls: { mk: R2rCore::BodySurface.handler { |_body, _node, _env| ["make()", :thing, false] } },
            values: { thing: R2rCore::BodySurface.handler { |body, node, _env, recv| node.name == :len ? ["#{body.wrap(recv)}.len()", :i64, true] : nil } },
            **parts)
  end

  def test_a_value_handler_lowers_methods_on_its_tag_and_declines_with_nil
    s = values_surface
    ir, = lower(s, "body do\n  mk.len.to_s\nend")
    assert_includes ir["expr"], "(make()).len()"
    assert_match(/test_body\.rb:\d+\z/, s.values.fetch(:thing).origin)
    assert_predicate s.values, :frozen?
    err = assert_raises(ToyBodyDsl::CompileError) { lower(s, "body do\n  mk.other\nend") }
    assert_includes err.message, "other"
  end

  def test_a_list_tag_may_be_looped_over_and_its_structs_are_readable
    s = values_surface(lists: { thing: :"struct:Item" }, structs: [ITEM])
    assert_equal [ITEM], s.structs
    assert_predicate s.lists, :frozen?
    ir, = lower(s, "body do\n  mk.each { |i| i.x }\n  \"ok\"\nend")
    assert_match(/for __e in \(make\(\)\)\.iter\(\) \{ let i = \(\*__e\)\.clone\(\);/, ir["locals"].join)
    err = assert_raises(ToyBodyDsl::CompileError) { lower(values_surface, "body do\n  mk.each { |i| i.x }\n  \"ok\"\nend") }
    assert_includes err.message, "`each` needs a list or a map"
  end

  def test_a_name_without_a_handler_is_not_a_receiver_call
    err = assert_raises(ToyBodyDsl::CompileError) { lower(surface, "body do\n  srv.ping\nend") }
    assert_includes err.message, "srv"
  end

  OPT_N = [{ "name" => "n", "type" => "i64", "optional" => true }].freeze
  OPT_S = [{ "name" => "s", "type" => "string", "optional" => true }].freeze

  def narrowed(src, fields)
    ir, = lower(surface, src, fields: fields)
    ir
  end

  def test_if_nil_narrows_a_nilable_local_to_a_match
    ir = narrowed("body do |n|\n  if n.nil?\n    \"none\"\n  else\n    n.to_s\n  end\nend", OPT_N)
    assert_equal "match n { None => { \"none\".to_string() }, Some(n) => { n.to_string() } }", ir["expr"]
  end

  def test_unless_nil_narrows_the_first_branch
    ir = narrowed("body do |n|\n  unless n.nil?\n    n.to_s\n  else\n    \"none\"\n  end\nend", OPT_N)
    assert_equal "match n { None => { \"none\".to_string() }, Some(n) => { n.to_string() } }", ir["expr"]
  end

  def test_not_nil_narrows_the_first_branch
    ir = narrowed("body do |n|\n  if !n.nil?\n    n.to_s\n  else\n    \"none\"\n  end\nend", OPT_N)
    assert_equal "match n { None => { \"none\".to_string() }, Some(n) => { n.to_string() } }", ir["expr"]
  end

  def test_nil_or_rest_runs_rest_on_the_unwrapped_local
    ir = narrowed("body do |n|\n  if n.nil? || n > 5\n    \"a\"\n  else\n    \"b\"\n  end\nend", OPT_N)
    assert_includes ir["expr"], "match n { None => true, Some(n) => n > 5 }"
  end

  def test_an_arm_that_does_not_read_the_local_matches_some_underscore
    ir = narrowed("body do |s|\n  if s.nil?\n    \"none\"\n  else\n    \"some\"\n  end\nend", OPT_S)
    assert_equal "match s { None => { \"none\".to_string() }, Some(_) => { \"some\".to_string() } }", ir["expr"]
  end

  def test_the_scrutinee_is_cloned_only_when_the_local_is_read_again_after_the_if
    again = narrowed("body do |s|\n  v = if s.nil?\n    \"none\"\n  else\n    s\n  end\n  v + s.to_s\nend", OPT_S)
    assert_includes again["locals"].join, "match s.clone() { None => "
    once = narrowed("body do |s|\n  v = if s.nil?\n    \"none\"\n  else\n    s\n  end\n  v\nend", OPT_S)
    assert_includes once["locals"].join, "match s { None => "
  end

  def test_a_guard_on_nil_unwraps_the_local_for_later_reads
    ir = narrowed("body do |s|\n  return \"none\" if s.nil?\n  s.upcase\nend", OPT_S)
    assert_equal ["let s = match s { Some(__v) => __v, None => return Ok(\"none\".to_string()) };"], ir["locals"]
  end

  def test_a_guard_inside_an_each_block_does_not_narrow
    fields = OPT_S + [{ "name" => "items", "type" => "string_list" }]
    ir = narrowed("body do |s, items|\n  items.each do |i|\n    i.upcase\n    return \"x\" if s.nil?\n    s.to_s\n  end\n  \"ok\"\nend", fields)
    assert_includes ir["locals"].join, "if s.is_none() { return Ok(\"x\".to_string()); }"
    refute_includes ir["locals"].join, "let s = match"
  end

  # ---- instance variables (BodySurface#ivars) ---------------------------------------------------------------------
  def ivar_surface(**parts) = surface(ivars: proc { |_body, _node, _env| nil }, **parts)

  def ivar_error(src, fields: [], surface: ivar_surface)
    assert_raises(ToyBodyDsl::CompileError) { lower(surface, src, fields: fields) }.message
  end

  def test_an_instance_variable_is_assigned_once_and_read_as_a_local_of_the_same_name
    ir, = lower(ivar_surface, "body do\n  @m = 5\n  @m.to_s\nend")
    assert_equal ["let m = 5;"], ir["locals"]
    assert_match(/\bm\b/, ir["expr"])
  end

  def test_an_instance_variable_is_refused_by_default_and_the_message_suggests_a_local
    msg = ivar_error("body do\n  @m = 5\n  @m.to_s\nend", surface: surface)
    assert_includes msg, "`@m`: ToyBodyDsl bodies have no instance variables; use a local `m = ...`"
    assert_includes ivar_error("body do\n  @m.to_s\nend", surface: surface), "have no instance variables"
  end

  def test_the_ivars_handler_is_called_before_lowering_and_can_refuse
    seen = []
    s = surface(ivars: proc { |body, node, _env| seen << [body.class, node.name] })
    lower(s, "body do\n  @m = 5\n  @m.to_s\nend")
    assert_equal [[R2rCore::Body, :@m]], seen
    s = surface(ivars: proc { |body, node, _env| body.bad(node, "no @m in this dialect") })
    assert_includes ivar_error("body do\n  @m = 5\n  @m.to_s\nend", surface: s), "no @m in this dialect"
  end

  def test_an_instance_variable_is_not_reassigned
    assert_includes ivar_error("body do\n  @m = 5\n  @m = 6\n  @m.to_s\nend"), "`@m` is already assigned (no reassignment)"
  end

  def test_an_instance_variable_and_a_local_of_the_same_name_clash_both_ways
    msg = ivar_error("body do\n  m = 1\n  @m = 5\n  @m.to_s\nend")
    assert_includes msg, "`@m` would share its Rust name with the local `m`"
    msg = ivar_error("body do\n  @m = 5\n  m = 1\n  @m.to_s\nend")
    assert_includes msg, "local `m` would share its Rust name with `@m`"
  end

  def test_an_instance_variable_name_is_snake_case_and_not_a_rust_keyword
    assert_includes ivar_error("body do\n  @fn = 5\n  @fn.to_s\nend"), "`@fn` must be snake_case and not a Rust keyword"
  end

  def test_an_unread_instance_variable_is_refused_like_an_unread_local
    assert_includes ivar_error("body do\n  @m = 5\n  \"ok\"\nend"), "instance variable `@m` is never read; remove it, or read it"
  end

  def test_an_instance_variable_read_before_it_is_assigned_is_refused
    assert_includes ivar_error("body do\n  @m.to_s\nend"), "`@m` is read before it is assigned; write `@m = ...` earlier in the body"
  end

  def test_an_instance_variable_must_be_assigned_at_the_top_level_of_the_body
    in_if = ivar_error("body do |n|\n  if n.nil?\n    @m = 1\n  end\n  \"ok\"\nend", fields: OPT_N)
    assert_includes in_if, "assign it at the top level of the body"
    in_each = ivar_error("body do |items|\n  items.each do |i|\n    @m = i\n  end\n  \"ok\"\nend", fields: [{ "name" => "items", "type" => "string_list" }])
    assert_includes in_each, "assign it at the top level of the body"
    in_branch_value = ivar_error("body do |n|\n  v = if n.nil?\n    @m = 1\n    2\n  else\n    3\n  end\n  v.to_s\nend", fields: OPT_N)
    assert_includes in_branch_value, "`@m` is assigned inside an if/unless branch, a helper or a nested expression; assign it at the top level of the body"
  end

  def test_if_nil_narrows_a_nilable_instance_variable
    src = "body do |n|\n  @m = n\n  if @m.nil?\n    \"none\"\n  else\n    @m.to_s\n  end\nend"
    ir, = lower(ivar_surface, src, fields: OPT_N)
    assert_equal ["let m = n;"], ir["locals"]
    assert_equal "match m { None => { \"none\".to_string() }, Some(m) => { m.to_string() } }", ir["expr"]
  end

  def test_unless_nil_narrows_a_nilable_instance_variable
    src = "body do |n|\n  @m = n\n  unless @m.nil?\n    @m.to_s\n  else\n    \"none\"\n  end\nend"
    ir, = lower(ivar_surface, src, fields: OPT_N)
    assert_equal "match m { None => { \"none\".to_string() }, Some(m) => { m.to_string() } }", ir["expr"]
  end

  def test_nil_or_rest_runs_rest_on_the_unwrapped_instance_variable
    src = "body do |n|\n  @m = n\n  if @m.nil? || @m > 5\n    \"a\"\n  else\n    \"b\"\n  end\nend"
    ir, = lower(ivar_surface, src, fields: OPT_N)
    assert_includes ir["expr"], "match m { None => true, Some(m) => m > 5 }"
  end

  def test_a_guard_on_nil_unwraps_the_instance_variable_for_later_reads
    ir, = lower(ivar_surface, "body do |s|\n  @t = s\n  return \"none\" if @t.nil?\n  @t.upcase\nend", fields: OPT_S)
    assert_equal ["let t = s.clone();", "let t = match t { Some(__v) => __v, None => return Ok(\"none\".to_string()) };"], ir["locals"]
  end

  def test_a_compound_condition_does_not_narrow_and_is_still_refused
    assert_raises(ToyBodyDsl::CompileError) do
      narrowed("body do |n|\n  if n.nil? && n > 1\n    \"a\"\n  else\n    \"b\"\n  end\nend", OPT_N)
    end
  end

  # `use(x)` is a statement that reads its argument, so a local in a branch is not "never read".
  USE = proc { |body, node, env| ["use(#{body.expr(body.call_args(node)[0], env)[0]});"] }

  def cond(src) = lower(surface(statements: { use: USE }), src, fields: I64_FIELDS)[0]

  def test_a_conditional_statement_emits_a_rust_block_and_the_body_continues
    ir = cond("body do |a|\n  if a > 1\n    x = a + 1\n    use(x)\n  end\n  \"ok\"\nend")
    assert_match(/\Aif .* \{ let x = .*; use\(x\); \}\z/, ir["locals"].join)
    assert_includes ir["expr"], "ok"
  end

  def test_an_unless_statement_negates_the_condition
    ir = cond("body do |a|\n  unless a > 1\n    x = a + 1\n    use(x)\n  end\n  \"ok\"\nend")
    assert_match(/\Aif !\(.*\) \{ let x = /, ir["locals"].join)
  end

  def test_conditional_statements_nest
    ir = cond("body do |a|\n  if a > 1\n    if a > 2\n      x = a\n      use(x)\n    end\n    y = a\n    use(y)\n  end\n  \"ok\"\nend")
    assert_match(/\Aif .* \{ if .* \{ let x = .*; use\(x\); \} let y = .*; use\(y\); \}\z/, ir["locals"].join)
  end

  def test_a_local_declared_in_a_conditional_is_undefined_after_it
    assert_raises(ToyBodyDsl::CompileError) { cond("body do |a|\n  if a > 1\n    x = a\n    use(x)\n  end\n  x.to_s\nend") }
  end

  def test_a_conditional_statement_needs_a_bool_condition
    err = assert_raises(ToyBodyDsl::CompileError) { cond("body do |a|\n  if a\n    x = a\n    use(x)\n  end\n  \"ok\"\nend") }
    assert_includes err.message, "condition must be bool"
  end

  # A dialect names its error kinds on its own Body subclass; the kernel reports raises only for one that does.
  class TwoKindBody < R2rCore::Body
    RAISE_KINDS = { key_error: "KeyError", runtime: "Runtime" }.freeze
  end

  RAISES_SRC = "body do |m|\n  raise \"empty\" if m.empty?\n  m.fetch(\"k\").to_s\nend"
  MAP_FIELDS = [{ "name" => "m", "type" => "map(i64)" }].freeze

  def lower_with(klass)
    blk = Prism.parse(RAISES_SRC).value.statements.body[0].block
    klass.new(surface, "t.rb", { "fields" => MAP_FIELDS }, [], {}, {}, nil).lower(blk)
  end

  def test_a_dialect_kind_table_lists_each_kind_with_its_sources
    ir = lower_with(TwoKindBody)
    assert_equal({ "KeyError" => ["fetch (line 3)"], "Runtime" => ["raise (line 2)"] }, ir["raises"])
    assert ir["fallible"]
  end

  def test_a_body_without_a_kind_table_has_no_raises_key
    ir = lower_with(R2rCore::Body)
    refute ir.key?("raises")
    assert ir["fallible"]
  end

  # A dialect that names its kinds supplies the rescue tables and hooks the kernel reads off its Body class.
  class RescueBody < R2rCore::Body
    RAISE_KINDS = { key_error: "KeyError", runtime: "Runtime" }.freeze
    CLASSES = { "KeyError" => :key_error, "RuntimeError" => :runtime, "StandardError" => :standard_error }.freeze
    GROUP = %i[key_error runtime].freeze
    PATTERNS = { key_error: "ToyError::KeyError(_)", runtime: "ToyError::Runtime(_)" }.freeze
    ERROR_TYPE = "ToyError"

    private

    def kind_error(kind, msg) = kind == :key_error ? "ToyError::KeyError(#{msg})" : "ToyError::Runtime(#{msg})"
    def rescued_class_name_code(var) = "#{var}.name()"
  end

  def lower_rescue(klass, src)
    blk = Prism.parse(src).value.statements.body[0].block
    ir = klass.new(surface, "t.rb", { "fields" => MAP_FIELDS }, [], {}, {}, nil).lower(blk)
    [ir, (ir["locals"] + [ir["expr"]]).join(" ")]
  end

  def test_a_rescue_statement_leaves_the_region_with_a_labelled_break
    ir, code = lower_rescue(RescueBody, "body do |m|\n  begin\n    m.fetch(\"k\")\n  rescue KeyError\n    0\n  end\n  \"ok\"\nend")
    assert_includes code, "let _ = { let __r = 'rescue1: {"
    assert_includes code, "Err(__x) => break 'rescue1 Err(ToyError::from(__x))"
    assert_includes code, "Ok::<_, ToyError>("
    assert_includes code, "Err(__err1 @ ToyError::KeyError(_)) =>"
    refute ir["raises"].key?("KeyError")
  end

  def test_a_rescue_value_takes_the_clause_value
    _, code = lower_rescue(RescueBody, "body do |m|\n  n = begin\n    m.fetch(\"k\")\n  rescue KeyError => e\n    e.message.length\n  end\n  n.to_s\nend")
    assert_includes code, "'rescue1:"
    assert_includes code, "__err1.to_string()"
  end

  def test_a_kind_no_clause_takes_goes_on_to_the_body
    ir, = lower_rescue(RescueBody, "body do |m|\n  begin\n    raise \"x\" if m.empty?\n    m.fetch(\"k\")\n  rescue KeyError\n    0\n  end\n  \"ok\"\nend")
    assert_equal ["Runtime"], ir["raises"].keys
  end

  def test_raise_message_in_a_region_breaks_to_it_with_the_runtime_kind
    _, code = lower_rescue(RescueBody, "body do |m|\n  n = begin\n    raise \"x\" if m.empty?\n    1\n  rescue RuntimeError\n    0\n  end\n  n.to_s\nend")
    assert_includes code, "break 'rescue1 Err(ToyError::Runtime(\"x\".to_string()"
    refute_includes code, "return Err(ToyError::Runtime(\"x\""
  end

  def test_a_bare_raise_in_a_clause_raises_the_caught_error_again
    ir, code = lower_rescue(RescueBody, "body do |m|\n  n = begin\n    m.fetch(\"k\")\n  rescue KeyError\n    raise\n  end\n  n.to_s\nend")
    assert_includes code, "return Err(__err1)"
    assert_equal ["KeyError"], ir["raises"].keys
  end

  def test_raise_kind_builds_the_dialects_error
    ir, code = lower_rescue(RescueBody, "body do |m|\n  raise KeyError, \"bad\" if m.empty?\n  \"ok\"\nend")
    assert_includes code, 'return Err(ToyError::KeyError("bad".to_string()))'
    assert_equal ["KeyError"], ir["raises"].keys
  end

  def test_a_dialect_that_names_no_kinds_refuses_rescue_and_the_typed_raises
    refusals = { "begin\n    m.fetch(\"k\")\n  rescue => e\n    \"x\"\n  end" => "`begin ... rescue` is not available",
                 "raise if m.empty?" => "a bare `raise` re-raises", "raise KeyError, \"x\" if m.empty?" =>
 "`raise Kind` is not available" }
    refusals.each do |stmt, want|
      err = assert_raises(ToyBodyDsl::CompileError) { lower_rescue(R2rCore::Body, "body do |m|\n  #{stmt}\n  \"ok\"\nend") }
      assert_includes err.message, "t.rb:2: "
      assert_includes err.message, want
    end
  end

  # A def is expanded inline where it is called. `defs_src` holds the defs, `body_src` the body block.
  def lower_defs(defs_src, body_src, fields: I64_FIELDS)
    defs = Prism.parse(defs_src).value.statements.body.select { |n| n.is_a?(Prism::DefNode) }.to_h { |d| [d.name.to_s, d] }
    blk = Prism.parse(body_src).value.statements.body[0].block
    body = R2rCore::Body.new(surface, "t.rb", { "fields" => fields }, [], {}, {}, nil)
    body.defs = defs
    body.lower(blk)
  end

  def test_a_def_called_as_a_statement_expands_inline_with_its_source_line
    ir = lower_defs("def ping\n  \"hi\".upcase\nend", "body do |a|\n  ping\n  a.to_s\nend")
    assert_match(/\A\{ \/\/ def ping, t\.rb:1\z/, ir["locals"][0])
    assert_match(/\Alet _ = .*;\z/, ir["locals"][1])

    assert_equal "}", ir["locals"][2]
  end

  def test_a_def_called_as_a_value_is_a_block_ending_in_its_value
    ir = lower_defs("def twice(n)\n  n * 2\nend", "body do |a|\n  twice(a).to_s\nend")
    assert_includes ir["expr"], "{ let n = a;\n"
    assert_match(/\}/, ir["expr"])
  end

  def test_a_def_binds_its_arguments_to_its_parameters
    ir = lower_defs("def add(x, y)\n  x + y\nend", "body do |a, b|\n  add(b, a).to_s\nend")
    assert_includes ir["expr"], "let x = b;\nlet y = a;"
  end

  def test_a_def_call_with_the_wrong_number_of_arguments_is_refused
    err = assert_raises(ToyBodyDsl::CompileError) { lower_defs("def twice(n)\n  n * 2\nend", "body do |a|\n  twice(a, a).to_s\nend") }
    assert_includes err.message, "def `twice` takes 1 argument (n), got 2"
  end

  def test_a_def_that_calls_itself_is_refused
    err = assert_raises(ToyBodyDsl::CompileError) { lower_defs("def spin\n  spin\nend", "body do |a|\n  spin\n  a.to_s\nend") }
    assert_includes err.message, "def `spin` calls itself (spin -> spin)"
  end

  def test_a_def_in_an_if_statement_keeps_its_opening_comment_on_a_line_of_its_own
    ir = lower_defs("def ping\n  \"hi\".upcase\nend", "body do |a|\n  if a > 0\n    ping\n  end\n  a.to_s\nend")
    assert_match(/\Aif .* \{ \{ \/\/ def ping, t\.rb:1\nlet _ = .*;\n\} \}\z/, ir["locals"].join)
  end

  def test_a_def_does_not_see_the_callers_locals
    err = assert_raises(ToyBodyDsl::CompileError) do
      lower_defs("def peek\n  x.to_s\nend", "body do |a|\n  x = a\n  peek\n  x.to_s\nend")
    end
    assert_includes err.message, "`x`"
  end

  def test_an_empty_def_and_a_def_value_ending_in_raise_are_refused
    err = assert_raises(ToyBodyDsl::CompileError) { lower_defs("def nothing\nend", "body do |a|\n  nothing\n  a.to_s\nend") }
    assert_includes err.message, "def `nothing` is empty"
    err = assert_raises(ToyBodyDsl::CompileError) { lower_defs("def boom\n  raise \"no\"\nend", "body do |a|\n  boom.to_s\nend") }
    assert_includes err.message, "def `boom` is used as a value but ends in `return` or `raise`"
  end

  # A def is method-scoped: a caller's later read of its own `x` is not a read of the def's `x`, so the def's
  # guard narrows the same whether or not the caller reads an `x` after the call.
  def test_a_def_guard_narrows_the_same_whatever_the_caller_reads_afterwards
    defs = "def f(x)\n  raise \"no\" if x.nil?\n  \"ok\"\nend"
    fields = [{ "name" => "m", "type" => "map(i64)" }]
    def_lines = lambda do |reader|
      ir = lower_defs(defs, "body do |m|\n  f(m[\"k\"])\n  #{reader} = 1\n  #{reader}.to_s\nend", fields: fields)
      ir["locals"][0..ir["locals"].index("}")]
    end
    assert_equal def_lines.call("y"), def_lines.call("x")
  end

  def test_a_def_that_raises_makes_the_body_fallible_like_an_inline_raise
    ir = lower_defs("def boom\n  raise \"no\"\nend", "body do |a|\n  boom\n  a.to_s\nend")
    assert ir["fallible"]
  end

  # An enum is a type on the value: a bare symbol is a value only where an enum is expected (the other side of ==/!=).
  ROLE = R2rCore::CompositeTypes::Enum.symbol(:i32, "role", { "human" => 0, "bot" => 2 })
  KIND = R2rCore::CompositeTypes::Enum.symbol(:string, "kind", { "note" => "note", "task" => "task" })

  def lower_enum(src)
    ctx = { role: ["__ctx.role", ROLE], kind: ["__ctx.kind.clone()", KIND], plain: ["__ctx.plain", :i32] }
    lower(surface(context: ctx), "body do\n  #{src}\nend", tool: "tool t")[0]["expr"]
  end

  def test_an_enum_typed_value_types_the_symbol_it_is_compared_with
    assert_includes lower_enum("(role == :bot).to_s"), "__ctx.role == 2"
    assert_includes lower_enum("(role != :human).to_s"), "__ctx.role != 0"
    assert_includes lower_enum("(kind == :task).to_s"), "__ctx.kind.clone() == \"task\""
  end

  def test_an_enum_typed_value_is_its_scalar_everywhere_else
    assert_includes lower_enum("(role == plain).to_s"), "__ctx.role == __ctx.plain"
    assert_includes lower_enum("role.to_s"), "__ctx.role.to_string()"
  end

  def test_a_symbol_outside_an_enum_comparison_is_refused
    err = assert_raises(ToyBodyDsl::CompileError) { lower_enum("(plain == :bot).to_s") }
    assert_match(/unsupported SymbolNode in body/, err.message)
  end

  def test_a_symbol_that_is_not_a_value_of_the_enum_names_the_values
    err = assert_raises(ToyBodyDsl::CompileError) { lower_enum("(role == :robot).to_s") }
    assert_match(/`:robot` is not a value of enum `role` \(values: human, bot\)/, err.message)
  end

  # A dialect subclass may override the literal, symbol, constant-call and checked-op hooks while inheriting
  # R2rCore::Body's expression lowering (used by gpui_dsl).
  class CustomExprBody < R2rCore::Body
    private

    def literal_int(n) = ["#{n.value}i64", :i64, true]
    def literal_str(n) = ["String::from(#{rstr(n.unescaped)})", :string, true]
    def read_symbol(n, _want) = ["theme.#{n.unescaped}", :i64, true]
    def checked_op(_node, op, l, r, _t, _rust) = ["rb_#{op == :+ ? 'add' : 'sub'}(#{wrap(l)}, #{wrap(r)})", :i64, true]
    def orderable?(t) = %i[i32 i64 f64 int string].include?(t)
  end

  def test_a_body_subclass_can_override_literal_symbol_and_checked_op_hooks
    blk = Prism.parse("body do\n  (:accent + 1).to_s\nend").value.statements.body[0].block
    ir = CustomExprBody.new(surface, "t.rb", { "fields" => [] }, [], {}, {}, nil).lower(blk)
    assert_equal "rb_add(theme.accent, 1i64).to_string()", ir["expr"]
    refute ir["fallible"]

    blk2 = Prism.parse("body do\n  (\"a\" < \"b\").to_s\nend").value.statements.body[0].block
    ir2 = CustomExprBody.new(surface, "t.rb", { "fields" => [] }, [], {}, {}, nil).lower(blk2)
    assert_equal "(String::from(\"a\") < String::from(\"b\")).to_string()", ir2["expr"]
  end
end
