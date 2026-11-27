# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"
require "r2r_core"

# The composition language server, driven with framed messages in a StringIO and a fake dialect registered here.
class TestLspServer < Minitest::Test
  D = R2rCore::Dialects
  C = R2rCore::Compose

  GOOD = <<~RB
    compose :app do
      part :daemon, dsl: :srv
      output :binary do
        serve :daemon
      end
    end
  RB
  TYPO = GOOD.sub("serve :daemon", "serve :deamon")

  def setup
    D.instance_variable_get(:@registry).clear
    @dir = Dir.mktmpdir
    entry = D::Entry.new(fn: "run", async: true, attribute: "#[tokio::main]", serves: true)
    D.register(root: :srv, name: "fake-srv", build: ->(*, **) { true }, entry: entry,
               part: ->(_file) { D::Part.new(source: "// srv\n", files: {}, deps: {}, dev_deps: {}) })
    File.write(File.join(@dir, "daemon.rbst"), "srv \"d\"\n")
    @path = File.join(@dir, "app.rbst")
    File.write(@path, GOOD)
    @uri = "file://#{@path}"
  end

  def teardown = FileUtils.remove_entry(@dir)

  def frame(hash)
    body = JSON.generate(hash)
    "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
  end

  def notification(method, params) = frame(jsonrpc: "2.0", method: method, params: params)

  def did_open(text, uri = @uri) = notification("textDocument/didOpen", textDocument: { uri: uri, text: text })

  def did_change(text) = notification("textDocument/didChange", textDocument: { uri: @uri }, contentChanges: [{ text: text }])

  def code_action(range) = frame(jsonrpc: "2.0", id: 7, method: "textDocument/codeAction", params: { textDocument: { uri: @uri }, range: range })

  # The messages the server wrote for these frames.
  def converse(*frames)
    out = StringIO.new
    R2rCore::Lsp::Server.new(StringIO.new(frames.join), out).run
    out.string.split(/Content-Length: \d+\r\n\r\n/).drop(1).map { |body| JSON.parse(body) }
  end

  def published(messages) = messages.select { |m| m["method"] == "textDocument/publishDiagnostics" }.map { |m| m["params"]["diagnostics"] }

  RANGE = { "start" => { "line" => 3, "character" => 10 }, "end" => { "line" => 3, "character" => 17 } }.freeze

  def test_initialize_advertises_full_sync_and_quick_fixes
    caps = converse(frame(jsonrpc: "2.0", id: 1, method: "initialize", params: {})).first.dig("result", "capabilities")
    assert_equal 1, caps["textDocumentSync"]
    assert_equal ["quickfix"], caps.dig("codeActionProvider", "codeActionKinds")
  end

  def test_an_unknown_part_is_published_at_its_token
    diagnostics = published(converse(did_open(TYPO))).last
    assert_equal 1, diagnostics.size
    d = diagnostics.first
    assert_equal "E-COMPOSE-UNKNOWN-PART", d["code"]
    assert_equal [1, "r2r"], [d["severity"], d["source"]]
    assert_equal RANGE, d["range"]
    assert_equal "daemon", d["relatedInformation"].first["message"][/`(\w+)`/, 1]
  end

  def test_a_quick_fix_replaces_the_token
    messages = converse(did_open(TYPO), code_action(RANGE))
    action = messages.find { |m| m["id"] == 7 }["result"].first
    assert_equal ["quickfix", true, "rename to `daemon`"], [action["kind"], action["isPreferred"], action["title"]]
    assert_equal 1, action["diagnostics"].size
    assert_equal [{ "range" => RANGE, "newText" => ":daemon" }], action["edit"]["changes"][@uri]
  end

  def test_no_quick_fix_away_from_the_error
    away = { "start" => { "line" => 0, "character" => 0 }, "end" => { "line" => 0, "character" => 3 } }
    assert_equal [], converse(did_open(TYPO), code_action(away)).find { |m| m["id"] == 7 }["result"]
  end

  def test_a_clean_composition_publishes_nothing
    assert_equal [[]], published(converse(did_open(GOOD)))
  end

  def test_a_file_that_is_not_a_composition_publishes_nothing
    other = File.join(@dir, "x.rb")
    assert_equal [[]], published(converse(did_open("puts 1\n", "file://#{other}")))
  end

  def test_the_buffer_not_the_disk_is_what_is_checked
    # disk holds GOOD; the open buffer has the typo, then is fixed again
    assert_equal [1, 0], published(converse(did_open(GOOD), did_change(TYPO), did_change(GOOD))).map(&:size).values_at(1, 2)
  end

  def test_close_clears
    assert_equal [], published(converse(did_open(TYPO), notification("textDocument/didClose", textDocument: { uri: @uri }))).last
  end

  def test_read_takes_text_instead_of_the_disk_file
    assert C.file?(@path, GOOD)
    refute C.file?(@path, "puts 1\n")
    assert_equal "app", C.read(@path, GOOD).name
    error = assert_raises(C::Error) { C.read(@path, TYPO) }
    assert_equal "E-COMPOSE-UNKNOWN-PART", error.diagnostic.code
    assert_includes error.message, "    serve :deamon"
    assert_equal "app", C.read(@path).name # the disk file is untouched
  end
end
