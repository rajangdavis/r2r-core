# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "json"
require "rbconfig"
require "timeout"
require "tmpdir"
require "r2r_core"

# `r2r lsp` as a forwarder, driven over pipes with a fake dialect server (test/fixtures/fake_lsp_child.rb) registered for
# the root keyword `fakeroot`, and the composition Server answering `compose` files in-process.
class TestLspForwarder < Minitest::Test
  D = R2rCore::Dialects
  FAKE = File.expand_path("fixtures/fake_lsp_child.rb", __dir__)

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
    D.instance_variable_get(:@lsp).clear
    D.register_lsp(roots: [:fakeroot], command: [RbConfig.ruby, FAKE])
    entry = D::Entry.new(fn: "run", async: true, attribute: "#[tokio::main]", serves: true)
    D.register(root: :srv, name: "fake-srv", build: ->(*, **) { true }, entry: entry,
               part: ->(_file) { D::Part.new(source: "// srv\n", files: {}, deps: {}, dev_deps: {}) })
    @dir = Dir.mktmpdir
    File.write(File.join(@dir, "daemon.rbst"), "srv \"d\"\n")
    @from_client, @to_forwarder = IO.pipe
    @from_forwarder, @to_client = IO.pipe
    @thread = Thread.new { R2rCore::Lsp::Forwarder.new(@from_client, @to_client).run }
    @seen = []
  end

  def teardown
    send_message(method: "exit")
    @thread.join(10) || @thread.kill
    FileUtils.remove_entry(@dir)
  end

  def send_message(hash)
    body = JSON.generate({ jsonrpc: "2.0" }.merge(hash))
    @to_forwarder.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
    @to_forwarder.flush
  end

  # The next message from the forwarder that the block accepts (the others are kept, in order, for later waits).
  def wait_for(&block)
    Timeout.timeout(15) do
      loop do
        if (i = @seen.index(&block))
          return @seen.delete_at(i)
        end
        raw = R2rCore::Lsp::Framing.read(@from_forwarder) or raise "forwarder closed"
        @seen << JSON.parse(raw)
      end
    end
  end

  def open(uri, text) = send_message(method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "ruby", version: 1, text: text } })

  def diagnostics_for(uri) = wait_for { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }.dig("params", "diagnostics")

  def test_initialize_offers_what_the_servers_offer_together
    send_message(id: 1, method: "initialize", params: {})
    caps = wait_for { |m| m["id"] == 1 }.dig("result", "capabilities")
    assert_equal 1, caps.dig("textDocumentSync", "change")
    %w[hoverProvider definitionProvider documentSymbolProvider inlayHintProvider completionProvider codeActionProvider].each do |key|
      assert caps[key], key
    end
  end

  def test_a_file_goes_to_the_server_of_its_root_keyword
    send_message(id: 1, method: "initialize", params: {})
    open("file:///x/a.rbst", "fakeroot \"a\"\n")
    assert_equal ["fake diagnostic"], diagnostics_for("file:///x/a.rbst").map { |d| d["message"] }
  end

  def test_a_child_notification_reaches_the_client_unchanged
    send_message(id: 1, method: "initialize", params: {})
    open("file:///x/a.rbst", "fakeroot \"a\"\n")
    log = wait_for { |m| m["method"] == "window/logMessage" }
    assert_equal "fake opened file:///x/a.rbst", log.dig("params", "message")
  end

  def test_a_request_gets_a_fresh_id_for_the_child_and_its_answer_comes_back_under_the_client_id
    send_message(id: 1, method: "initialize", params: {})
    open("file:///x/a.rbst", "fakeroot \"a\"\n")
    send_message(id: 7, method: "textDocument/hover", params: { textDocument: { uri: "file:///x/a.rbst" }, position: { line: 0, character: 0 } })
    answer = wait_for { |m| m["id"] == 7 }
    child_id = answer.dig("result", "contents")[/\d+\z/].to_i
    refute_equal 7, child_id
    assert_operator child_id, :>, 0
  end

  def test_a_compose_file_keeps_the_composition_diagnostic
    path = File.join(@dir, "app.rbst")
    send_message(id: 1, method: "initialize", params: {})
    open("file://#{path}", TYPO)
    assert_equal 1, diagnostics_for("file://#{path}").size
    open("file://#{path}.2", GOOD)
    assert_empty diagnostics_for("file://#{path}.2")
  end

  def test_an_unknown_root_is_told_no_dsl_is_implemented_and_gets_null_answers
    send_message(id: 1, method: "initialize", params: {})
    open("file:///x/b.rbst", "nobody \"b\"\n")
    found = diagnostics_for("file:///x/b.rbst")
    assert_equal [2], found.map { |d| d["severity"] }
    assert_match(/\Ano DSL implemented for the root keyword `nobody` \(there is `compose`, `srv`, `fakeroot`\)\z/, found[0]["message"])
    assert_equal({ "line" => 0, "character" => 10 }, found[0].dig("range", "end"))
    send_message(method: "textDocument/didChange", params: { textDocument: { uri: "file:///x/b.rbst", version: 2 }, contentChanges: [{ text: "somebody \"b\"\n" }] })
    assert_match(/`somebody`/, diagnostics_for("file:///x/b.rbst")[0]["message"])
    send_message(id: 8, method: "textDocument/hover", params: { textDocument: { uri: "file:///x/b.rbst" }, position: { line: 0, character: 0 } })
    answer = wait_for { |m| m["id"] == 8 }
    assert answer.key?("result")
    assert_nil answer["result"]
  end

  def test_editing_the_root_keyword_moves_the_file_to_the_other_route
    send_message(id: 1, method: "initialize", params: {})
    open("file:///x/c.rbst", "")
    assert_match(/\Ano DSL declared: a \.rbst file starts with/, diagnostics_for("file:///x/c.rbst")[0]["message"])
    send_message(method: "textDocument/didChange", params: { textDocument: { uri: "file:///x/c.rbst", version: 2 }, contentChanges: [{ text: "fakeroot \"c\"\n" }] })
    assert_equal ["fake diagnostic"], diagnostics_for("file:///x/c.rbst").map { |d| d["message"] }
  end

  def test_a_fragment_goes_to_the_server_of_the_dsl_it_names_and_to_none_when_that_dsl_has_none
    D.register_lsp(roots: [:fragment], command: ["no-such-server"]) # where a fragment that names no DSL goes
    entry = D::Entry.new(fn: "run", async: true, attribute: "#[tokio::main]", serves: true)
    D.register(root: :fakeroot, name: "fake", build: ->(*, **) { true }, entry: entry, domain: :fake)
    D.register(root: :quiet, name: "quiet", build: ->(*, **) { true }, entry: entry, domain: :silent)
    send_message(id: 1, method: "initialize", params: {})
    open("file:///x/f.rbst", "fragment dsl: :fake do\nend\n")
    assert_equal ["fake diagnostic"], diagnostics_for("file:///x/f.rbst").map { |d| d["message"] }
    open("file:///x/g.rbst", "fragment dsl: :silent do\nend\n")
    assert_equal [], diagnostics_for("file:///x/g.rbst")
  end

  # The symbols of a composition file are asked of the server of its entry part, about the part's file.
  def test_the_symbols_of_a_compose_file_are_asked_of_its_entry_parts_server
    path = File.join(@dir, "app.rbst")
    File.write(path, "compose :app do\n  part :daemon, dsl: :srv\n  part :editor, dsl: :fake\n  output :binary do\n    entry :editor\n  end\nend\n")
    File.write(File.join(@dir, "editor.rbst"), "fakeroot \"e\"\n")
    send_message(id: 1, method: "initialize", params: {})
    open("file://#{path}", File.read(path))
    send_message(id: 9, method: "textDocument/documentSymbol", params: { textDocument: { uri: "file://#{path}" } })
    assert_equal [{ "name" => "file://#{File.join(@dir, "editor.rbst")}" }], wait_for { |m| m["id"] == 9 }["result"]
  end

  # Asked for the symbols of a folder, with no file of it open, the forwarder answers with those of its composition.
  def test_the_symbols_of_a_folder_are_those_of_the_composition_in_it
    File.write(File.join(@dir, "app.rbst"), "compose :app do\n  part :editor, dsl: :fake\n  output :binary do\n    entry :editor\n  end\nend\n")
    File.write(File.join(@dir, "editor.rbst"), "fakeroot \"e\"\n")
    send_message(id: 1, method: "initialize", params: {})
    send_message(id: 9, method: "textDocument/documentSymbol", params: { textDocument: { uri: "file://#{@dir}" } })
    assert_equal [{ "name" => "file://#{File.join(@dir, "editor.rbst")}" }], wait_for { |m| m["id"] == 9 }["result"]
  end

  def test_a_file_that_is_no_rbst_file_is_told_nothing
    send_message(id: 1, method: "initialize", params: {})
    open("file:///x/notes.txt", "sup dude\n")
    assert_empty diagnostics_for("file:///x/notes.txt")
  end

  def test_two_root_keywords_are_no_dsl
    assert_match(/more than one root keyword \(srv, fakeroot\)/, D.no_dsl("srv \"a\"\nfakeroot \"b\"\n"))
    assert_nil D.no_dsl("srv \"a\"\n")
    assert_nil D.no_dsl("compose :app do\nend\n")
  end

  def test_initialize_offers_the_tokens_and_their_legend
    send_message(id: 1, method: "initialize", params: {})
    provider = wait_for { |m| m["id"] == 1 }.dig("result", "capabilities", "semanticTokensProvider")
    assert_equal R2rCore::Lsp::Tokens::TYPES, provider.dig("legend", "tokenTypes")
    assert provider["full"]
  end

  def test_the_tokens_of_any_open_file_are_answered_here
    send_message(id: 1, method: "initialize", params: {})
    open("file:///x/t.rbst", "nobody :b do # hi\nend\n")
    send_message(id: 9, method: "textDocument/semanticTokens/full", params: { textDocument: { uri: "file:///x/t.rbst" } })
    kinds = R2rCore::Lsp::Tokens::TYPES
    function, symbol, keyword, comment = %w[function symbol keyword comment].map { |k| kinds.index(k) }
    # nobody | :b (the colon, then the name) | do | # hi | end
    assert_equal [0, 0, 6, function, 0, 0, 7, 1, symbol, 0, 0, 1, 1, symbol, 0, 0, 2, 2, keyword, 0, 0, 3, 4, comment, 0, 1, 0, 3, keyword, 0],
                 wait_for { |m| m["id"] == 9 }.dig("result", "data")
    send_message(id: 10, method: "textDocument/semanticTokens/full", params: { textDocument: { uri: "file:///x/unopened.rbst" } })
    assert_nil wait_for { |m| m["id"] == 10 }["result"]
    open("file:///x/notes.txt", "sup dude\n")
    send_message(id: 11, method: "textDocument/semanticTokens/full", params: { textDocument: { uri: "file:///x/notes.txt" } })
    assert_nil wait_for { |m| m["id"] == 11 }["result"], "a file that is no .rbst file is not Ruby text"
  end

  def test_tokens_count_utf16_units_and_split_a_token_over_several_lines
    tokens = R2rCore::Lsp::Tokens
    # "é" is two bytes and one unit; the emoji is four bytes and two units.
    assert_equal [[0, 0, 1, "function"], [0, 2, 1, "string"], [0, 3, 3, "string"], [0, 6, 1, "string"], [0, 8, 3, "comment"]],
                 tokens.of("x \"é\u{1F600}\" # é\n")
    assert_equal [[0, 0, 6, "comment"], [1, 0, 5, "comment"], [2, 0, 4, "comment"]], tokens.of("=begin\nwords\n=end\n")
    assert_equal [[0, 0, 1, "function"], [0, 2, 4, "string"], [1, 0, 3, "string"], [2, 0, 3, "string"], [3, 0, 1, "string"]],
                 tokens.of("x <<~A\n  a\n  b\nA\n")
    assert_equal [[0, 0, 5, "variable"], [0, 8, 1, "number"], [1, 0, 4, "type"], [1, 6, 4, "property"], [1, 11, 4, "keyword"]],
                 tokens.of("@rows = 1\nKind  key: true\n")
  end

  def test_register_lsp_refuses_a_root_two_servers_claim
    error = assert_raises(D::Error) { D.register_lsp(roots: %i[other fakeroot], command: ["x"]) }
    assert_match(/`fakeroot` already has a language server/, error.message)
    assert_nil D.lsp_for(:other), "a refused registration claims nothing"
    assert_equal [RbConfig.ruby, FAKE], D.lsp_for("fakeroot")
  end

  def test_missing_known_dialect_publishes_code_offers_quickfix_and_hot_reroutes_on_install
    from_c, to_f = IO.pipe
    from_f, to_c = IO.pipe
    installed = []
    installer = lambda do |gem_name|
      installed << gem_name
      D.register_lsp(roots: [:tui], command: [RbConfig.ruby, FAKE])
      { gem: gem_name, loaded: true }
    end
    th = Thread.new { R2rCore::Lsp::Forwarder.new(from_c, to_c, installer: installer).run }
    send_f = lambda do |h|
      b = JSON.generate({ jsonrpc: "2.0" }.merge(h))
      to_f.write("Content-Length: #{b.bytesize}\r\n\r\n#{b}")
      to_f.flush
    end
    buf = []
    await_f = lambda do |&blk|
      Timeout.timeout(10) do
        loop do
          if (i = buf.index(&blk))
            return buf.delete_at(i)
          end

          raw = R2rCore::Lsp::Framing.read(from_f) or raise "closed"
          buf << JSON.parse(raw)
        end
      end
    end

    send_f.call(id: 1, method: "initialize", params: {})
    caps = await_f.call { |m| m["id"] == 1 }.dig("result", "capabilities")
    assert_includes caps.dig("executeCommandProvider", "commands"), "r2r.installDialect"

    uri = "file:///x/app.rbst"
    send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "ruby", version: 1, text: "tui \"app\"\n" } })
    diags = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }.dig("params", "diagnostics")
    assert_equal "E-DSL-MISSING", diags.first["code"]
    assert_includes diags.first["message"], "ratatui_dsl"

    send_f.call(id: 2, method: "textDocument/codeAction", params: { textDocument: { uri: uri }, range: { start: { line: 0, character: 0 }, end: { line: 0, character: 3 } } })
    actions = await_f.call { |m| m["id"] == 2 }["result"]
    assert_equal "r2r.installDialect", actions.first.dig("command", "command")
    assert_equal ["ratatui_dsl"], actions.first.dig("command", "arguments")

    send_f.call(id: 3, method: "workspace/executeCommand", params: { command: "r2r.installDialect", arguments: ["ratatui_dsl"] })
    res = await_f.call { |m| m["id"] == 3 }["result"]
    assert_equal ["ratatui_dsl"], installed
    assert_equal "ratatui_dsl", res["installed"]
    rerouted = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }.dig("params", "diagnostics")
    assert_equal ["fake diagnostic"], rerouted.map { |d| d["message"] }
  ensure
    send_f&.call(method: "exit")
    th&.join(5) || th&.kill
  end
end
