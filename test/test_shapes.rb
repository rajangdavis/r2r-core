# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"
require "r2r_core"

# Shapes: `shape NAME do field ... end`, a types file (`shapes "file.rbst"`), and `operation OP, takes: SHAPE` in an
# external part and in a `connect ... do` block, where the provider's fields must satisfy the shape.
class TestShapes < Minitest::Test
  D = R2rCore::Dialects
  C = R2rCore::Compose
  S = R2rCore::Shapes
  COMMAND = D::Entry.new(fn: "run", async: false, attribute: nil, from: "run_from")
  SERVER = D::Entry.new(fn: "run", async: true, attribute: "#[tokio::main]", serves: true)
  TAKES = { cmd: { in: :top }, verb: { takes: :operation, ir: { list: "verbs", line: "line" }, types: %w[string i32] } }.freeze

  def setup
    D.instance_variable_get(:@registry).clear
    @dir = Dir.mktmpdir
    part = ->(_file, connect: nil) { D::Part.new(source: "//\n", files: {}, deps: {}, dev_deps: {}) }
    client = ->(_file, over:, bin:, part:, ops:) { { source: "// #{part}\n", deps: {} } }
    D.register(root: :mcpsrv, domain: :mcp, name: "fake-mcp", build: ->(*, **) { true }, entry: SERVER, part: part, client: client)
    D.register(root: :cmd, name: "fake-cmd", build: ->(*, **) { true }, entry: COMMAND, part: part, schema: TAKES,
               read: ->(_file) { { "verbs" => [] } })
    File.write(File.join(@dir, "cli.rbst"), "cmd \"c\"\n")
  end

  def teardown = FileUtils.remove_entry(@dir)

  PAIR = "  shape :pair do\n    field :a, :i32\n    field :b, :i32, optional: true\n  end\n"
  CALC = "  part :calc, external: true do\n    operation :add do\n      field :a, :i32\n      field :b, :i32, optional: true\n    end\n  end\n"
  CONNECT = "connect :cli, to: :calc, over: :mcp do\n      operation :add, takes: :pair\n    end"

  # Line 2 is the first line of `top`; `output` follows `top` and its first statement is the line after.
  def composition(top, output = "entry :cli")
    path = File.join(@dir, "app.rbst")
    File.write(path, "compose :app do\n#{top}  part :cli, dsl: :cmd\n  output :binary do\n    #{output}\n  end\nend\n")
    path
  end

  def refused(top, *needles, output: "entry :cli")
    e = assert_raises(C::Error) { C.read(composition(top, output)) }
    needles.each { |n| assert_includes e.message, n }
    e
  end

  def test_differences_are_empty_for_the_same_fields_in_any_order
    shape = { fields: [{ name: "a", type: "i32", optional: false }, { name: "b", type: "string", optional: true }] }
    assert_empty S.differences(shape, shape[:fields].reverse)
    assert_empty S.differences(shape, [{ name: "b", type: :string, optional: true, max: 3 }, { name: "a", type: "i32", optional: false }])
  end

  def test_differences_name_each_missing_changed_and_extra_field
    shape = { fields: [{ name: "a", type: "i32", optional: false }, { name: "b", type: "string", optional: true }, { name: "c", type: "bool", optional: false }] }
    input = [{ name: "a", type: "i64", optional: false }, { name: "b", type: "string", optional: false }, { name: "d", type: "f64", optional: true }]
    assert_equal ["it has no field `c` (the shape has `c`, `bool`)", "field `a` is `i64` (the shape says `i32`)",
                  "field `b` is `string` (the shape says optional `string`)", "field `d` (optional `f64`) is not in the shape"],
                 S.differences(shape, input)
  end

  def test_a_part_run_alone_finds_the_operations_of_the_parts_it_is_connected_to
    composition(CALC, "entry :cli\n    connect :cli, to: :calc, over: :mcp")
    link, = C.links_of(File.join(@dir, "cli.rbst"))
    assert_equal ["calc", "calc_client", ["add"]], [link[:provider], link[:client], link[:operations].map { |op| op[:name] }]
  end

  def test_an_external_operation_takes_a_shapes_fields
    spec = C.read(composition("#{PAIR}  part :calc, external: true do\n    operation :add, takes: :pair\n  end\n"))
    assert_equal [{ name: "a", type: "i32", optional: false }, { name: "b", type: "i32", optional: true }],
                 spec.members.first.operations.first[:input]
  end

  def test_takes_and_a_block_together_are_refused
    refused("#{PAIR}  part :calc, external: true do\n    operation :add, takes: :pair do\n    end\n  end\n", "app.rbst:7:", "names a shape (`takes: SHAPE`) or declares its fields in a block, not both")
  end

  def test_an_unknown_shape_is_refused_with_the_known_ones
    refused("#{PAIR}  part :calc, external: true do\n    operation :add, takes: :pear\n  end\n", "app.rbst:7:", "no shape `pear` is declared above this line (shapes: pair)")
    refused("  part :calc, external: true do\n    operation :add, takes: :pair\n  end\n", "app.rbst:3:", "no shape `pair`", "declare one with `shape :pair do")
    refused("#{PAIR}  part :calc, external: true do\n    operation :add, takes: \"pair\"\n  end\n", "app.rbst:7:", "`takes:` names a shape, as a symbol")
  end

  def test_malformed_and_duplicate_shapes
    refused("  shape :pair\n", "app.rbst:2:", "expected `shape NAME do field NAME, TYPE ... end`")
    refused("  shape :pair do\n    about :x\n  end\n", "app.rbst:3:", "unknown statement in shape `pair`")
    refused("  shape :pair do\n    field :a, :i32, optional: false\n  end\n", "app.rbst:3:", "expected `field NAME, TYPE` or `field NAME, TYPE, optional: true`")
    refused("#{PAIR}#{PAIR}", "app.rbst:6:", "shape `pair` is already declared at app.rbst:2")
  end

  def test_a_types_file_declares_shapes
    File.write(File.join(@dir, "types.rbst"), "shapes do\n#{PAIR}end\n")
    spec = C.read(composition("  shapes \"types.rbst\"\n  part :calc, external: true do\n    operation :add, takes: :pair\n  end\n"))
    assert_equal %w[a b], spec.members.first.operations.first[:input].map { |f| f[:name] }
    refused("  shapes \"types.rbst\"\n#{PAIR}", "app.rbst:3:", "shape `pair` is already declared at types.rbst:2")
  end

  def test_a_types_file_that_is_missing_or_malformed_is_refused
    refused("  shapes \"nope.rbst\"\n", "app.rbst:2:", "`shapes`: no file nope.rbst")
    refused("  shapes :types\n", "app.rbst:2:", "expected `shapes \"file.rbst\"`")
    File.write(File.join(@dir, "types.rbst"), "shape :pair do\nend\n")
    refused("  shapes \"types.rbst\"\n", "types.rbst:1:", "a types file is one `shapes do shape NAME do ... end ... end`")
    File.write(File.join(@dir, "types.rbst"), "shapes do\n  part :x\nend\n")
    refused("  shapes \"types.rbst\"\n", "types.rbst:2:", "unknown statement in `shapes`")
  end

  def test_a_connected_operation_that_satisfies_its_shape_is_read
    spec = C.read(composition("#{PAIR}#{CALC}", CONNECT))
    assert_equal %w[add], spec.connections.first[:operations].map { |o| o[:name] }
  end

  def test_a_connected_operation_that_does_not_satisfy_its_shape_is_refused
    e = refused("#{PAIR}#{CALC.sub(":b, :i32, optional: true", ":b, :string")}", "app.rbst:15:",
                "operation `add` takes shape `pair`, but part `calc` (app.rbst:7) disagrees: field `b` is `string` (the shape says optional `i32`)",
                "fix: change the fields at app.rbst:7 to match, or change shape `pair` (app.rbst:2)", output: CONNECT)
    assert_equal [7, 2], e.diagnostic.related.map { |r| r[:line] || r.line }
  end

  def test_the_shape_is_checked_against_the_name_the_consumer_sees
    renamed = "connect :cli, to: :calc, over: :mcp do\n      resolve :add, from: :calc, as: :plus\n      operation :plus, takes: :pair\n    end"
    assert_equal %w[plus], C.read(composition("#{PAIR}#{CALC}", renamed)).connections.first[:operations].map { |o| o[:name] }
    refused("#{PAIR}#{CALC}", "app.rbst:16:", "`operation :add`: this connect has no operation `add` (it has: plus)", output: renamed.sub("operation :plus", "operation :add"))
  end

  def test_malformed_and_duplicate_takes_lines_in_connect
    block = ->(inner) { "connect :cli, to: :calc, over: :mcp do\n      #{inner}\n    end" }
    refused("#{PAIR}#{CALC}", "app.rbst:15:", "expected `operation OP, takes: SHAPE`", output: block.call("operation :add"))
    refused("#{PAIR}#{CALC}", "app.rbst:16:", "`operation :add` is already given a shape at line 15",
            output: block.call("operation :add, takes: :pair\n      operation :add, takes: :pair"))
    refused("#{PAIR}#{CALC}", "app.rbst:15:", "no shape `pare`", output: block.call("operation :add, takes: :pare"))
  end
end
