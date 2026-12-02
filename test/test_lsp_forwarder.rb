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

  # -- K14 external multi-language LSP routing tests ---------------------------------------------------

  FAKE_EXT = File.expand_path("fixtures/fake_ext_lsp_child.rb", __dir__)

  def with_external_forwarder(config:, reaper_interval: 15, init_params: {})
    from_c, to_f = IO.pipe
    from_f, to_c = IO.pipe
    th = Thread.new { R2rCore::Lsp::Forwarder.new(from_c, to_c, external_config: config, reaper_interval: reaper_interval).run }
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

          raw = R2rCore::Lsp::Framing.read(from_f) or raise "forwarder closed"
          buf << JSON.parse(raw)
        end
      end
    end

    send_f.call(id: 1, method: "initialize", params: init_params)
    await_f.call { |m| m["id"] == 1 }
    yield send_f, await_f
  ensure
    begin
      send_f&.call(method: "exit")
    rescue IOError, SystemCallError
      nil
    end
    to_f&.close unless to_f&.closed?
    th&.join(5) || th&.kill
    [from_c, from_f, to_c].each { |io| io.close if io && !io.closed? }
  end

  def wait_for_log_line(log_file, pattern, timeout: 5)
    Timeout.timeout(timeout) do
      loop do
        if File.file?(log_file)
          content = File.read(log_file)
          return content if content.match?(pattern)
        end
        sleep 0.02
      end
    end
  end

  def test_external_routing_for_ruby_rust_markdown_and_cargo_guard
    log_rs = File.join(@dir, "rust.log")
    log_rb = File.join(@dir, "ruby.log")
    log_md = File.join(@dir, "md.log")

    crate = File.join(@dir, "my_crate")
    FileUtils.mkdir_p(File.join(crate, "src"))
    File.write(File.join(crate, "Cargo.toml"), "[package]\nname = \"my_crate\"\n")
    rs_path = File.join(crate, "src", "main.rs")
    File.write(rs_path, "fn main() {}\n")

    bare_dir = File.join(@dir, "bare_rs")
    FileUtils.mkdir_p(bare_dir)
    bare_rs = File.join(bare_dir, "orphan.rs")
    File.write(bare_rs, "fn orphan() {}\n")

    gem_dir = File.join(@dir, "my_gem")
    FileUtils.mkdir_p(File.join(gem_dir, "lib"))
    File.write(File.join(gem_dir, "Gemfile"), "source 'https://rubygems.org'\n")
    rb_path = File.join(gem_dir, "lib", "app.rb")
    File.write(rb_path, "class App; end\n")

    md_path = File.join(@dir, "README.md")
    File.write(md_path, "# Hello\n")

    env = {
      "R2R_LSP_RUST" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=rust --log-file=#{log_rs}",
      "R2R_LSP_RUBY" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=ruby --log-file=#{log_rb}",
      "R2R_LSP_MARKDOWN" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=markdown --log-file=#{log_md}"
    }
    cfg = R2rCore::Lsp::External::Config.new(env: env)

    with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      # 1. Rust file inside Cargo crate routes with crate rootUri
      rs_uri = "file://#{rs_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: rs_uri, languageId: "rust", version: 1, text: "fn main() {}\n" } })
      rs_diag = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == rs_uri }
      assert_includes rs_diag.dig("params", "diagnostics", 0, "message"), "root=file://#{crate}"
      assert_match(/init:file:\/\/#{Regexp.escape(crate)}:/, wait_for_log_line(log_rs, /init:/))

      # 2. Rust file WITHOUT Cargo.toml MUST NOT spawn a child
      bare_uri = "file://#{bare_rs}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: bare_uri, languageId: "rust", version: 1, text: "fn orphan() {}\n" } })
      bare_diag = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == bare_uri }
      assert_empty bare_diag.dig("params", "diagnostics")
      send_f.call(id: 20, method: "textDocument/hover", params: { textDocument: { uri: bare_uri }, position: { line: 0, character: 0 } })
      assert_nil await_f.call { |m| m["id"] == 20 }["result"]
      refute_includes File.read(log_rs), bare_dir

      # 3. Ruby file routes with Gemfile rootUri
      rb_uri = "file://#{rb_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: rb_uri, languageId: "ruby", version: 1, text: "class App; end\n" } })
      rb_diag = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == rb_uri }
      assert_includes rb_diag.dig("params", "diagnostics", 0, "message"), "root=file://#{gem_dir}"

      # 4. Markdown file routes with workspace rootUri
      md_uri = "file://#{md_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: md_uri, languageId: "markdown", version: 1, text: "# Hello\n" } })
      md_diag = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == md_uri }
      assert_includes md_diag.dig("params", "diagnostics", 0, "message"), "root=file://#{@dir}"
    end
  end

  def test_external_concurrency_cap_and_lru_eviction
    log_rs = File.join(@dir, "lru.log")
    crate_a = File.join(@dir, "crate_a")
    crate_b = File.join(@dir, "crate_b")
    [crate_a, crate_b].each do |c|
      FileUtils.mkdir_p(File.join(c, "src"))
      File.write(File.join(c, "Cargo.toml"), "[package]\nname = \"#{File.basename(c)}\"\n")
      File.write(File.join(c, "src", "lib.rs"), "pub fn f() {}\n")
    end

    env = {
      "R2R_LSP_RUST" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=rust --log-file=#{log_rs}",
      "R2R_LSP_MAX_RUST" => "1"
    }
    cfg = R2rCore::Lsp::External::Config.new(env: env)

    with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      uri_a = "file://#{File.join(crate_a, 'src', 'lib.rs')}"
      uri_b = "file://#{File.join(crate_b, 'src', 'lib.rs')}"

      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri_a, languageId: "rust", version: 1, text: "pub fn a() {}\n" } })
      await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri_a }

      # Opening crate B with max_rust=1 must evict crate A cleanly (shutdown + exit + empty diagnostics)
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri_b, languageId: "rust", version: 1, text: "pub fn b() {}\n" } })
      cleared_a = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri_a && m.dig("params", "diagnostics").empty? }
      assert_empty cleared_a.dig("params", "diagnostics")

      diag_b = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri_b }
      assert_includes diag_b.dig("params", "diagnostics", 0, "message"), "root=file://#{crate_b}"

      log_text = wait_for_log_line(log_rs, /exit:file:\/\/#{Regexp.escape(crate_a)}/)
      assert_includes log_text, "shutdown:file://#{crate_a}"
      assert_includes log_text, "exit:file://#{crate_a}"
    end
  end

  def test_external_idle_reaper_stops_idle_child
    log_rb = File.join(@dir, "idle.log")
    rb_path = File.join(@dir, "idle.rb")
    File.write(rb_path, "puts 1\n")

    env = {
      "R2R_LSP_RUBY" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=ruby --log-file=#{log_rb}",
      "R2R_LSP_IDLE_SECS" => "0.5"
    }
    cfg = R2rCore::Lsp::External::Config.new(env: env)

    with_external_forwarder(config: cfg, reaper_interval: 0.05, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      uri = "file://#{rb_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "ruby", version: 1, text: "puts 1\n" } })
      await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri && !m.dig("params", "diagnostics").empty? }

      # Wait for reaper to evict the idle child and clear diagnostics
      cleared = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri && m.dig("params", "diagnostics").empty? }
      assert_empty cleared.dig("params", "diagnostics")
      log_text = wait_for_log_line(log_rb, /exit:/)
      assert_includes log_text, "shutdown:"
    end
  end

  def test_external_pull_diagnostics_and_did_save
    crate = File.join(@dir, "pull_crate")
    FileUtils.mkdir_p(File.join(crate, "src"))
    File.write(File.join(crate, "Cargo.toml"), "[package]\nname = \"pull\"\n")
    rs_path = File.join(crate, "src", "main.rs")
    File.write(rs_path, "fn main() {}\n")

    env = {
      "R2R_LSP_RUST" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=rust --pull-diag"
    }
    cfg = R2rCore::Lsp::External::Config.new(env: env)

    with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      uri = "file://#{rs_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "rust", version: 1, text: "fn main() {}\n" } })
      d1 = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }
      assert_equal ["pull diag v1 saves=0"], d1.dig("params", "diagnostics").map { |d| d["message"] }

      send_f.call(method: "textDocument/didChange", params: { textDocument: { uri: uri, version: 2 }, contentChanges: [{ text: "fn main() { let x = 1; }\n" }] })
      d2 = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }
      assert_equal ["pull diag v2 saves=0"], d2.dig("params", "diagnostics").map { |d| d["message"] }

      send_f.call(method: "textDocument/didSave", params: { textDocument: { uri: uri } })
      log_msg = await_f.call { |m| m["method"] == "window/logMessage" }
      assert_includes log_msg.dig("params", "message"), "ext saved #{uri} #1"
      d3 = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }
      assert_equal ["pull diag v2 saves=1"], d3.dig("params", "diagnostics").map { |d| d["message"] }
    end
  end

  def test_external_semantic_tokens_and_markdown_fallbacks
    crate = File.join(@dir, "tok_crate")
    FileUtils.mkdir_p(File.join(crate, "src"))
    File.write(File.join(crate, "Cargo.toml"), "[package]\nname = \"tok\"\n")
    rs_path = File.join(crate, "src", "main.rs")
    rb_path = File.join(@dir, "script.rb")
    md_path = File.join(@dir, "DOC.md")

    env = {
      "R2R_LSP_RUST" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=rust --semantic-tokens",
      "R2R_LSP_RUBY" => "off",
      "R2R_LSP_MARKDOWN" => "off"
    }
    cfg = R2rCore::Lsp::External::Config.new(env: env, path_probe: ->(_) { false })
    kinds = R2rCore::Lsp::Tokens::TYPES

    with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      # 1. Ruby gets immediate Prism semantic tokens even when external ruby-lsp is off
      rb_uri = "file://#{rb_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: rb_uri, languageId: "ruby", version: 1, text: "def hi # ok\nend\n" } })
      send_f.call(id: 30, method: "textDocument/semanticTokens/full", params: { textDocument: { uri: rb_uri } })
      rb_toks = await_f.call { |m| m["id"] == 30 }.dig("result", "data")
      assert_equal R2rCore::Lsp::Tokens.data("def hi # ok\nend\n"), rb_toks

      # 2. Rust remaps child legend into Tokens::TYPES, skipping unmappedCustom while preserving deltas
      rs_uri = "file://#{rs_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: rs_uri, languageId: "rust", version: 1, text: "pub struct Foo;\n" } })
      send_f.call(id: 31, method: "textDocument/semanticTokens/full", params: { textDocument: { uri: rs_uri } })
      rs_toks = await_f.call { |m| m["id"] == 31 }.dig("result", "data")
      expected_rs = [
        0, 0, 3, kinds.index("keyword"), 0,
        0, 10, 4, kinds.index("type"), 0,
        1, 6, 3, kinds.index("variable"), 0,
        0, 5, 4, kinds.index("function"), 0
      ]
      assert_equal expected_rs, rs_toks

      # 3. Markdown falls back to built-in tokens & heading symbols when no external Markdown child exists
      md_uri = "file://#{md_path}"
      md_text = "# Top\n## Child\nUse `foo`\n"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: md_uri, languageId: "markdown", version: 1, text: md_text } })
      send_f.call(id: 32, method: "textDocument/semanticTokens/full", params: { textDocument: { uri: md_uri } })
      md_toks = await_f.call { |m| m["id"] == 32 }.dig("result", "data")
      assert_equal R2rCore::Lsp::External.markdown_tokens(md_text), md_toks

      send_f.call(id: 33, method: "textDocument/documentSymbol", params: { textDocument: { uri: md_uri } })
      md_syms = await_f.call { |m| m["id"] == 33 }["result"]
      assert_equal %w[Top Child], md_syms.map { |s| s["name"] }
      assert_equal ["", "Top"], md_syms.map { |s| s["containerName"] }
    end
  end

  def test_external_handshake_requests_answered_without_hanging
    crate = File.join(@dir, "hs_crate")
    FileUtils.mkdir_p(File.join(crate, "src"))
    File.write(File.join(crate, "Cargo.toml"), "[package]\nname = \"hs\"\n")
    rs_path = File.join(crate, "src", "main.rs")
    log_hs = File.join(@dir, "hs.log")

    env = {
      "R2R_LSP_RUST" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=rust --handshake-requests --log-file=#{log_hs}"
    }
    cfg = R2rCore::Lsp::External::Config.new(env: env)

    with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      uri = "file://#{rs_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "rust", version: 1, text: "fn main() {}\n" } })
      send_f.call(id: 40, method: "textDocument/hover", params: { textDocument: { uri: uri }, position: { line: 0, character: 0 } })
      hover = await_f.call { |m| m["id"] == 40 }
      assert_includes hover.dig("result", "contents", "value"), "handshake=true"
      assert_includes wait_for_log_line(log_hs, /handshake:ok:3/), "handshake:ok:3"
    end
  end

  def test_external_did_change_configuration_disables_and_reconfigures_live
    log_1 = File.join(@dir, "cfg1.log")
    log_2 = File.join(@dir, "cfg2.log")
    rb_path = File.join(@dir, "cfg.rb")
    File.write(rb_path, "puts 1\n")

    cmd1 = "#{RbConfig.ruby} #{FAKE_EXT} --lang=ruby-v1 --log-file=#{log_1}"
    cmd2 = "#{RbConfig.ruby} #{FAKE_EXT} --lang=ruby-v2 --log-file=#{log_2}"
    cfg = R2rCore::Lsp::External::Config.new(env: { "R2R_LSP_RUBY" => cmd1 })

    with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      uri = "file://#{rb_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "ruby", version: 1, text: "puts 1\n" } })
      d1 = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }
      assert_includes d1.dig("params", "diagnostics", 0, "message"), "ruby-v1"

      # Disable Ruby live via workspace/didChangeConfiguration
      send_f.call(method: "workspace/didChangeConfiguration", params: {
        settings: { languages: { ruby: { enabled: false } } }
      })
      cleared = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri && m.dig("params", "diagnostics").empty? }
      assert_empty cleared.dig("params", "diagnostics")
      assert_includes wait_for_log_line(log_1, /exit:/), "shutdown:"

      # Reconfigure & re-enable Ruby with cmd2 live
      send_f.call(method: "workspace/didChangeConfiguration", params: {
        settings: { languages: { ruby: { enabled: true, command: cmd2 } } }
      })
      d2 = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri && !m.dig("params", "diagnostics").empty? }
      assert_includes d2.dig("params", "diagnostics", 0, "message"), "ruby-v2"
      assert_includes wait_for_log_line(log_2, /init:/), "init:"
    end
  end

  def test_external_global_cap_evicts_lru_across_languages
    log_rs = File.join(@dir, "g_rs.log")
    log_rb = File.join(@dir, "g_rb.log")
    log_md = File.join(@dir, "g_md.log")

    crate = File.join(@dir, "g_crate")
    FileUtils.mkdir_p(File.join(crate, "src"))
    File.write(File.join(crate, "Cargo.toml"), "[package]\nname = \"g\"\n")
    rs_path = File.join(crate, "src", "main.rs")
    rb_path = File.join(@dir, "g.rb")
    md_path = File.join(@dir, "g.md")
    [rs_path, rb_path, md_path].each { |p| File.write(p, "x\n") }

    env = {
      "R2R_LSP_RUST" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=rust --log-file=#{log_rs}",
      "R2R_LSP_RUBY" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=ruby --log-file=#{log_rb}",
      "R2R_LSP_MARKDOWN" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=markdown --log-file=#{log_md}",
      "R2R_LSP_MAX_EXTERNAL" => "2"
    }
    cfg = R2rCore::Lsp::External::Config.new(env: env)

    with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      rb_uri = "file://#{rb_path}"
      rs_uri = "file://#{rs_path}"
      md_uri = "file://#{md_path}"

      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: rb_uri, languageId: "ruby", version: 1, text: "x = 1\n" } })
      await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == rb_uri }

      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: rs_uri, languageId: "rust", version: 1, text: "fn main() {}\n" } })
      await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == rs_uri }

      # Touch Ruby so Rust becomes the overall LRU external child
      send_f.call(id: 50, method: "textDocument/hover", params: { textDocument: { uri: rb_uri }, position: { line: 0, character: 0 } })
      await_f.call { |m| m["id"] == 50 }

      # Opening Markdown hits max_external=2 -> evicts Rust (LRU), keeping Ruby alive
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: md_uri, languageId: "markdown", version: 1, text: "# Hi\n" } })
      cleared_rs = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == rs_uri && m.dig("params", "diagnostics").empty? }
      assert_empty cleared_rs.dig("params", "diagnostics")
      await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == md_uri }

      assert_includes wait_for_log_line(log_rs, /exit:/), "shutdown:"
      refute_includes File.read(log_rb), "exit:"
    end
  end

  def test_external_enoent_circuit_breaker_and_markdown_child_capability_fallback
    rb_path = File.join(@dir, "missing_bin.rb")
    md_path = File.join(@dir, "fallback.md")
    File.write(rb_path, "puts 1\n")
    File.write(md_path, "# Section\n## Detail\n")

    env = {
      "R2R_LSP_RUBY" => "/nonexistent/no-such-ruby-lsp-binary",
      "R2R_LSP_MARKDOWN" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=markdown --no-doc-symbol"
    }
    cfg = R2rCore::Lsp::External::Config.new(env: env)

    with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      # Missing binary publishes empty diagnostics and caches failure without crashing
      rb_uri = "file://#{rb_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: rb_uri, languageId: "ruby", version: 1, text: "puts 1\n" } })
      empty_diag = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == rb_uri }
      assert_empty empty_diag.dig("params", "diagnostics")
      send_f.call(id: 60, method: "textDocument/hover", params: { textDocument: { uri: rb_uri }, position: { line: 0, character: 0 } })
      assert_nil await_f.call { |m| m["id"] == 60 }["result"]

      # External Markdown child without documentSymbolProvider or semanticTokensProvider falls back to built-in helpers
      md_uri = "file://#{md_path}"
      md_text = "# Section\n## Detail\n"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: md_uri, languageId: "markdown", version: 1, text: md_text } })
      await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == md_uri }

      send_f.call(id: 61, method: "textDocument/documentSymbol", params: { textDocument: { uri: md_uri } })
      syms = await_f.call { |m| m["id"] == 61 }["result"]
      assert_equal %w[Section Detail], syms.map { |s| s["name"] }

      send_f.call(id: 62, method: "textDocument/semanticTokens/full", params: { textDocument: { uri: md_uri } })
      toks = await_f.call { |m| m["id"] == 62 }.dig("result", "data")
      assert_equal R2rCore::Lsp::External.markdown_tokens(md_text), toks
    end
  end

  def test_external_crash_backoff_and_did_change_configuration_reset
    log_crash = File.join(@dir, "crash.log")
    rb_path = File.join(@dir, "crash.rb")
    File.write(rb_path, "puts 1\n")

    cmd = "#{RbConfig.ruby} #{FAKE_EXT} --lang=ruby --crash-immediately --log-file=#{log_crash}"
    cfg = R2rCore::Lsp::External::Config.new(env: { "R2R_LSP_RUBY" => cmd })

    with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      uri = "file://#{rb_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "ruby", version: 1, text: "puts 1\n" } })
      empty_diag = await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }
      assert_empty empty_diag.dig("params", "diagnostics")
      assert_equal 1, wait_for_log_line(log_crash, /crash:\d+/).lines.count { |l| l.start_with?("crash:") }

      # While in crash backoff, immediate requests return nil without respawning the crashing child.
      send_f.call(id: 70, method: "textDocument/hover", params: { textDocument: { uri: uri }, position: { line: 0, character: 0 } })
      assert_nil await_f.call { |m| m["id"] == 70 }["result"]
      assert_equal 1, File.readlines(log_crash).count { |l| l.start_with?("crash:") }

      # workspace/didChangeConfiguration touching :ruby clears the failure/backoff state immediately.
      send_f.call(method: "workspace/didChangeConfiguration", params: {
        settings: { languages: { ruby: { enabled: true } } }
      })
      send_f.call(id: 71, method: "textDocument/hover", params: { textDocument: { uri: uri }, position: { line: 0, character: 0 } })
      assert_nil await_f.call { |m| m["id"] == 71 }["result"]
      log_text = wait_for_log_line(log_crash, /\A(?:crash:\d+\n){2}\z/)
      assert_equal 2, log_text.lines.count { |l| l.start_with?("crash:") }
    end
  end

  def test_external_did_close_is_forwarded_to_child
    log_close = File.join(@dir, "close.log")
    probe_script = File.join(@dir, "close_probe.rb")
    File.write(probe_script, <<~'RUBY')
      require "json"
      $stdout.binmode
      log_path = ARGV[0]
      def log_line(path, line) = File.open(path, "a") { |f| f.puts(line) }
      def send_msg(hash)
        body = JSON.generate(hash)
        $stdout.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
        $stdout.flush
      end
      loop do
        len = nil
        loop do
          line = $stdin.gets("\n") or exit 0
          line = line.chomp
          break if line.empty? && len
          len = Regexp.last_match(1).to_i if line =~ /\AContent-Length:\s*(\d+)/i
        end
        msg = JSON.parse($stdin.read(len))
        case msg["method"]
        when "initialize"
          send_msg(jsonrpc: "2.0", id: msg["id"], result: { capabilities: { textDocumentSync: { openClose: true, change: 1 } } })
        when "textDocument/didOpen"
          uri = msg.dig("params", "textDocument", "uri")
          log_line(log_path, "open:#{uri}")
          send_msg(jsonrpc: "2.0", method: "textDocument/publishDiagnostics", params: { uri: uri, diagnostics: [] })
        when "textDocument/didClose"
          uri = msg.dig("params", "textDocument", "uri")
          log_line(log_path, "close:#{uri}")
        when "shutdown"
          send_msg(jsonrpc: "2.0", id: msg["id"], result: nil)
        when "exit"
          exit 0
        end
      end
    RUBY

    rb_path = File.join(@dir, "closing.rb")
    File.write(rb_path, "puts 1\n")
    cfg = R2rCore::Lsp::External::Config.new(env: { "R2R_LSP_RUBY" => "#{RbConfig.ruby} #{probe_script} #{log_close}" })

    with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      uri = "file://#{rb_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "ruby", version: 1, text: "puts 1\n" } })
      await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }
      assert_includes wait_for_log_line(log_close, /open:#{Regexp.escape(uri)}/), "open:#{uri}"

      send_f.call(method: "textDocument/didClose", params: { textDocument: { uri: uri } })
      assert_includes wait_for_log_line(log_close, /close:#{Regexp.escape(uri)}/), "close:#{uri}"
    end
  end

  def test_rust_semantic_tokens_fallback_without_cargo_toml_and_no_spawn
    log_rs = File.join(@dir, "no_spawn_rust.log")
    bare_dir = File.join(@dir, "orphan_rs")
    FileUtils.mkdir_p(bare_dir)
    rs_path = File.join(bare_dir, "buffers.rs")
    src = "pub fn count(n: usize) -> usize { n + 1 }\n"
    File.write(rs_path, src)

    env = { "R2R_LSP_RUST" => "#{RbConfig.ruby} #{FAKE_EXT} --lang=rust --semantic-tokens --log-file=#{log_rs}" }
    cfg = R2rCore::Lsp::External::Config.new(env: env)

    with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      uri = "file://#{rs_path}"
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "rust", version: 1, text: src } })
      await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }

      send_f.call(id: 80, method: "textDocument/semanticTokens/full", params: { textDocument: { uri: uri } })
      toks = await_f.call { |m| m["id"] == 80 }.dig("result", "data")
      refute_empty toks
      assert_equal R2rCore::Lsp::External.rust_tokens(src), toks
      refute File.exist?(log_rs), "rust-analyzer must NOT spawn without an enclosing Cargo.toml"
    end
  end

  def test_rust_semantic_tokens_fallback_on_empty_error_missing_legend_and_enoent
    probe_script = File.join(@dir, "rust_tok_probe.rb")
    File.write(probe_script, <<~'RUBY')
      require "json"
      $stdout.binmode
      mode = ARGV[0]
      def send_msg(hash)
        body = JSON.generate(hash)
        $stdout.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
        $stdout.flush
      end
      loop do
        len = nil
        loop do
          line = $stdin.gets("\n") or exit 0
          line = line.chomp
          break if line.empty? && len
          len = Regexp.last_match(1).to_i if line =~ /\AContent-Length:\s*(\d+)/i
        end
        msg = JSON.parse($stdin.read(len))
        case msg["method"]
        when "initialize"
          caps = { textDocumentSync: { openClose: true, change: 1 } }
          if mode != "no-legend"
            caps[:semanticTokensProvider] = {
              legend: { tokenTypes: %w[keyword struct function], tokenModifiers: [] },
              full: true
            }
          end
          send_msg(jsonrpc: "2.0", id: msg["id"], result: { capabilities: caps })
        when "textDocument/didOpen"
          uri = msg.dig("params", "textDocument", "uri")
          send_msg(jsonrpc: "2.0", method: "textDocument/publishDiagnostics", params: { uri: uri, diagnostics: [] })
        when "textDocument/semanticTokens/full"
          if mode == "error"
            send_msg(jsonrpc: "2.0", id: msg["id"], error: { code: -32603, message: "cargo metadata failed" })
          else
            send_msg(jsonrpc: "2.0", id: msg["id"], result: { data: [] })
          end
        when "shutdown"
          send_msg(jsonrpc: "2.0", id: msg["id"], result: nil)
        when "exit"
          exit 0
        end
      end
    RUBY

    crate = File.join(@dir, "fallback_crate")
    FileUtils.mkdir_p(File.join(crate, "src"))
    File.write(File.join(crate, "Cargo.toml"), "[package]\nname = \"fb\"\n")
    rs_path = File.join(crate, "src", "lib.rs")
    src = "pub fn greet() { println!(\"hi\"); }\n"
    File.write(rs_path, src)
    uri = "file://#{rs_path}"
    expected = R2rCore::Lsp::External.rust_tokens(src)
    refute_empty expected

    %w[empty error no-legend].each_with_index do |mode, idx|
      cfg = R2rCore::Lsp::External::Config.new(env: { "R2R_LSP_RUST" => "#{RbConfig.ruby} #{probe_script} #{mode}" })
      with_external_forwarder(config: cfg, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
        send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "rust", version: 1, text: src } })
        await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }

        req_id = 90 + idx
        send_f.call(id: req_id, method: "textDocument/semanticTokens/full", params: { textDocument: { uri: uri } })
        toks = await_f.call { |m| m["id"] == req_id }.dig("result", "data")
        assert_equal expected, toks, "mode=#{mode} should fall back to External.rust_tokens"
      end
    end

    # Unavailable rust-analyzer binary (ENOENT) inside a Cargo crate also falls back cleanly
    cfg_enoent = R2rCore::Lsp::External::Config.new(env: { "R2R_LSP_RUST" => "/nonexistent/no-such-rust-analyzer" })
    with_external_forwarder(config: cfg_enoent, init_params: { rootUri: "file://#{@dir}" }) do |send_f, await_f|
      send_f.call(method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "rust", version: 1, text: src } })
      await_f.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri }

      send_f.call(id: 95, method: "textDocument/semanticTokens/full", params: { textDocument: { uri: uri } })
      toks = await_f.call { |m| m["id"] == 95 }.dig("result", "data")
      assert_equal expected, toks, "ENOENT rust-analyzer should fall back to External.rust_tokens"
    end
  end
end
