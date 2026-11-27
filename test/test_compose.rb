# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "r2r_core"

# A language server in a composition: `part NAME, external: true, command: "..."` and `connect ..., over: :lsp`.
class TestComposeLanguageServer < Minitest::Test
  APP = <<~RB
    compose :app do
      part :language, external: true, command: "r2r lsp"
      part :editor, dsl: :win
      output :binary do
        connect :editor, to: :language, over: :lsp
      end
    end
  RB
  LINK = { provider: "language", over: :lsp, command: %w[r2r lsp] }.freeze

  # The composition in a folder with editor.rbst, of a dialect that takes operations and, with `lsp`, a language server.
  def with_composition(text, lsp: true)
    Dir.mktmpdir do |dir|
      R2rCore::Dialects.instance_variable_get(:@registry).clear
      entry = R2rCore::Dialects::Entry.new(fn: "run", async: false, attribute: nil, serves: false)
      R2rCore::Dialects.register(root: :win, name: "fake-win", build: ->(*, **) { true }, entry: entry,
                                 schema: { "win" => { takes: :operation, ir: { list: "operations", line: "line" }, types: %i[string], lsp: lsp } },
                                 read: ->(_f) { { "operations" => [] } },
                                 part: ->(_f, connect: nil) { R2rCore::Dialects::Part.new(source: connect.inspect, files: {}, deps: {}, dev_deps: {}) })
      File.write(File.join(dir, "editor.rbst"), "win \"e\"\n")
      path = File.join(dir, "app.rbst")
      File.write(path, text)
      yield path, File.join(dir, "editor.rbst")
    end
  end

  def refused(text, code, **opts)
    with_composition(text, **opts) do |path, _|
      error = assert_raises(R2rCore::Compose::Error) { R2rCore::Compose.read(path) }
      assert_equal code, error.diagnostic.code
    end
  end

  def test_the_consumer_is_handed_the_command_and_no_client_is_written
    with_composition(APP) do |path, _|
      spec = R2rCore::Compose.read(path)
      assert_equal %w[r2r lsp], spec.members.find { |m| m.name == "language" }.command
      assert_equal({}, R2rCore::Compose.send(:clients_of, spec))
      parts = R2rCore::Compose.send(:parts_of, spec)
      assert_equal [LINK].inspect, parts.values.first.source
    end
  end

  def test_a_part_finds_the_outline_of_its_composition_without_any_dialect
    with_composition(APP.sub("connect :editor", "entry :editor\n    connect :editor")) do |path, editor|
      R2rCore::Dialects.instance_variable_get(:@registry).clear
      whole = { path: path, name: "app", entry: "editor", parts: [["language", nil, 2], ["editor", editor, 3]] }
      assert_equal whole, R2rCore::Compose.outline_beside(editor)
      assert_nil R2rCore::Compose.outline_beside(File.join(File.dirname(editor), "other.rbst"))
    end
  end

  def test_a_part_run_alone_finds_its_servers_without_any_dialect
    with_composition(APP) do |_, editor|
      R2rCore::Dialects.instance_variable_get(:@registry).clear
      assert_equal [LINK], R2rCore::Compose.servers_of(editor)
      assert_equal [], R2rCore::Compose.servers_of(File.join(File.dirname(editor), "other.rbst"))
    end
  end

  def test_a_part_run_alone_finds_every_connection_of_its_composition
    with_composition(APP) do |_, editor|
      assert_equal [LINK], R2rCore::Compose.links_of(editor)
      assert_equal [], R2rCore::Compose.links_of(File.join(File.dirname(editor), "other.rbst"))
    end
  end

  def test_what_is_refused
    refused(APP.sub("over: :lsp", "over: :mcp"), "E-COMPOSE-TRANSPORT-UNREACHABLE")
    refused(APP.sub("command: \"r2r lsp\"", "command: \" \""), "E-COMPOSE-PART-COMMAND")
    refused(APP.sub("command: \"r2r lsp\"", "command: \"r2r lsp\" do\n  end"), "E-COMPOSE-PART-COMMAND-USAGE")
    refused(APP.sub("external: true, command: \"r2r lsp\"", "external: true do\n    operation :add\n  end"), "E-COMPOSE-LSP-NOT-A-PROGRAM")
    refused(APP, "E-COMPOSE-CONSUMER-NO-LSP", lsp: false)
  end

  # A part with its own crates states a crate's folder from its own folder, or whole (a crate elsewhere on the machine).
  def test_a_crate_named_by_its_whole_path_keeps_it
    member = R2rCore::Compose::Member.new("editor")
    part = R2rCore::Dialects::Part.new(crates: {}, deps: { "store" => '{ path = "store" }', "raj-text" => '{ path = "/src/raj-text" }' })
    deps = R2rCore::Compose.send(:rooted, member, part).deps
    assert_equal '{ path = "editor/store" }', deps["store"]
    assert_equal '{ path = "/src/raj-text" }', deps["raj-text"]
  end

  def test_a_taking_dialect_without_ir_has_no_declaration_clashes
    schema = { mcp: { takes: :operation, types: %i[string] } }
    assert_equal [], R2rCore::Exposed.declarations(schema, { "tools" => [{ "name" => "reload", "line" => 3 }] }, "exec.rbst")
  end
end
