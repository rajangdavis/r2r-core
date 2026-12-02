# frozen_string_literal: true

require "json"
require "open3"
require_relative "external"
require_relative "framing"
require_relative "server"
require_relative "tokens"
require_relative "uri"

module R2rCore
  module Lsp
    # `r2r lsp`: the one language server the editor starts for every DSL file (and configured external
    # language files: Ruby, Rust, Markdown), forwarding each file to the editor server of its dialect or
    # language.
    #
    # A `.rbst` document's route is decided from the root keyword of its text (Dialects.root_of) when it
    # is opened, and again when an edit changes it: `compose` is answered in-process by the composition
    # Server, a root some dialect registered with Dialects.register_lsp goes to that dialect's server,
    # anything else gets null answers and a warning that no DSL is declared for it (Dialects.no_dsl).
    # Non-`.rbst` documents classified by `External.language_for` (`:ruby`, `:rust`, `:markdown`) route to
    # per-root external language servers subject to strict resource-safety caps (per-language & global
    # concurrency limits with LRU eviction, idle reaping, Cargo.toml guard for Rust, and crash circuit
    # breaker). Set R2R_LSP_LOG=FILE to log traffic.
    class Forwarder
      # What the composition Server, dialect servers, and external servers offer together (full sync, no save text).
      CAPABILITIES = {
        textDocumentSync: { openClose: true, change: 1, save: { includeText: false } },
        hoverProvider: true, definitionProvider: true, referencesProvider: true, documentSymbolProvider: true,
        inlayHintProvider: true, completionProvider: { triggerCharacters: [".", ":", "|", " "] },
        codeActionProvider: { codeActionKinds: ["quickfix"] },
        executeCommandProvider: { commands: ["r2r.installDialect"] },
        semanticTokensProvider: { legend: { tokenTypes: Tokens::TYPES, tokenModifiers: [] }, full: true }
      }.freeze

      BACKOFFS = [1.0, 5.0, 15.0].freeze
      HEALTHY_UPTIME_SECS = 5.0

      ExternalRoute = Struct.new(:lang, :argv, :root)
      Child = Struct.new(
        :route, :argv, :stdin, :wait, :lock, :ready, :queue, :init_id, :inbox,
        :external, :root, :last_used, :capabilities, :pull_diagnostics, :token_legend,
        :stopped_intentionally, :started_at
      )
      Doc = Struct.new(:text, :version, :language, :route)
      Pending = Struct.new(:client_id, :child, :kind, :uri)
      Failure = Struct.new(:permanent, :count, :retry_after)

      # The one writer to the client; a frame goes out whole, whichever thread sends it.
      class Writer
        def initialize(io)
          @io = io
          @lock = Mutex.new
          io.binmode if io.respond_to?(:binmode)
        end

        def write(data) = @lock.synchronize { @io.write(data).tap { @io.flush } }
        def flush = nil
      end

      def initialize(input, output, installer: nil, external_config: nil, reaper_interval: 15)
        @input = input
        @input.binmode if @input.respond_to?(:binmode)
        @client = Writer.new(output)
        @compose = Server.new(nil, @client)
        @installer = installer || ->(gem_name) { Dialects::Catalog.install(gem_name) }
        @external_config = external_config || External::Config.new
        @reaper_interval = reaper_interval
        @lock = Mutex.new # guards everything below that a child's reader or reaper thread also touches
        @children = {}   # route (Array or ExternalRoute) => Child
        @docs = {}       # uri => Doc
        @from_client = {} # child-bound request id => Pending
        @from_child = {}  # client-bound request id => [Child, the child's own id]
        @failed_external = {} # ExternalRoute => Failure
        @pull_diag_latest = {} # uri => child-bound request id
        @next_id = 0
        @init_params = {}
        @workspace_root = nil
        @exit = false
        @reaper_lock = Mutex.new
        @reaper_cv = ConditionVariable.new
        @reaper_thread = nil
      end

      def run
        start_reaper
        until @exit
          raw = Framing.read(@input) or break
          log("<-", raw)
          begin
            dispatch(JSON.parse(raw))
          rescue StandardError => e
            log("!!", "#{e.class}: #{e.message}\n#{e.backtrace.to_a.first(8).join("\n")}")
          end
        end
      ensure
        stop_children
      end

      private

      def dispatch(message)
        if message["method"].nil? then answer_child(message)
        elsif message.key?("id") then request(message)
        else notification(message)
        end
      end

      def request(message)
        case message["method"]
        when "initialize"
          @init_params = message["params"] || {}
          @workspace_root = extract_workspace_root(@init_params)
          reply(message["id"], { capabilities: CAPABILITIES, serverInfo: { name: "r2r", version: R2rCore::VERSION } })
        when "shutdown"
          live_children.each { |child| forward_request(child, message, nil) }
          reply(message["id"], nil)
        when "textDocument/semanticTokens/full"
          handle_semantic_tokens(message)
        when "workspace/executeCommand"
          execute_command(message)
        else
          uri = uri_of(message)
          route = uri && @lock.synchronize { @docs[uri]&.route }
          if route == :compose && message["method"] == "textDocument/documentSymbol" then compose_symbols(message, uri)
          elsif route == :compose then @compose.receive(message)
          elsif message["method"] == "textDocument/documentSymbol" && External.language_for(uri) == :markdown
            handle_markdown_symbols(message, uri, route)
          elsif child_route?(route) && (child = child_for(route))
            touch(child)
            forward_request(child, message, message["id"])
          elsif route == :none && message["method"] == "textDocument/codeAction" then reply(message["id"], missing_dialect_actions(uri))
          elsif message["method"] == "textDocument/documentSymbol" && (found = composition_in(uri)) then compose_symbols(message, found)
          else reply(message["id"], nil)
          end
        end
      end

      def notification(message)
        method = message["method"]
        td = message.dig("params", "textDocument") || {}
        case method
        when "exit" then @reaper_lock.synchronize { @exit = true; @reaper_cv.broadcast }
        when "textDocument/didOpen" then open_document(td)
        when "textDocument/didChange" then change_document(message)
        when "textDocument/didSave" then save_document(message)
        when "textDocument/didClose" then close_document(td["uri"], message)
        when "$/cancelRequest" then cancel(message.dig("params", "id"))
        when "workspace/didChangeConfiguration" then change_configuration(message)
        else
          if (uri = td["uri"])
            route = @lock.synchronize { @docs[uri]&.route }
            if route == :compose then @compose.receive(message)
            elsif child_route?(route) && (child = child_for(route))
              touch(child)
              send_to(child, message)
            end
          else
            live_children.each { |child| send_to(child, message) }
          end
        end
      end

      # -- semantic tokens & markdown symbols ---------------------------------------------------------------

      def handle_semantic_tokens(message)
        uri = uri_of(message).to_s
        doc = @lock.synchronize { @docs[uri] }
        return reply(message["id"], nil) unless doc

        lang = uri.end_with?(".rbst") ? :rbst : External.language_for(uri)
        case lang
        when :rbst, :ruby
          reply(message["id"], { data: Tokens.data(doc.text) })
        when :rust
          if doc.route.is_a?(ExternalRoute) && (child = child_for(doc.route))
            touch(child)
            ready, legend = child.lock.synchronize { [child.ready, child.token_legend] }
            if ready && (legend.nil? || legend.empty?)
              reply(message["id"], { data: External.rust_tokens(doc.text) })
            else
              forward_request(child, message, message["id"], kind: :semantic_tokens, uri: uri)
            end
          else
            reply(message["id"], { data: External.rust_tokens(doc.text) })
          end
        when :markdown
          if doc.route.is_a?(ExternalRoute) && (child = child_for(doc.route))
            touch(child)
            ready, legend = child.lock.synchronize { [child.ready, child.token_legend] }
            if ready && (legend.nil? || legend.empty?)
              reply(message["id"], { data: External.markdown_tokens(doc.text) })
            else
              forward_request(child, message, message["id"], kind: :semantic_tokens, uri: uri)
            end
          else
            reply(message["id"], { data: External.markdown_tokens(doc.text) })
          end
        else
          reply(message["id"], nil)
        end
      end

      def handle_markdown_symbols(message, uri, route)
        doc = @lock.synchronize { @docs[uri] }
        return reply(message["id"], nil) unless doc

        if route.is_a?(ExternalRoute) && (child = child_for(route))
          touch(child)
          ready, has_symbols = child.lock.synchronize { [child.ready, child.capabilities["documentSymbolProvider"]] }
          if ready && !has_symbols
            reply(message["id"], External.markdown_symbols(doc.text, uri))
          else
            forward_request(child, message, message["id"], kind: :document_symbol_md, uri: uri)
          end
        else
          reply(message["id"], External.markdown_symbols(doc.text, uri))
        end
      end

      # -- documents ----------------------------------------------------------------------------------------

      def child_route?(route) = route.is_a?(Array) || route.is_a?(ExternalRoute)

      def route_for(text, uri = nil)
        if uri.nil? || uri.to_s.end_with?(".rbst")
          root = Dialects.root_of(text)
          return :none unless root
          return :compose if root == :compose
          # A fragment that names its DSL (`fragment dsl: :ui do`) goes to that DSL's server, or to none when it has none.
          if root == :fragment && (dsl = Dialects.fragment_dsl(text))
            return Dialects.lsp_for_dsl(dsl) || :none
          end

          return Dialects.lsp_for(root) || :none
        end

        lang = External.language_for(uri)
        return :none unless lang
        return :none unless @external_config.enabled?(lang)

        argv = @external_config.command_for(lang)
        return :none unless argv && !argv.empty?

        root = External.root_for(lang, uri, workspace_root: @workspace_root)
        return :none unless root

        ExternalRoute.new(lang, argv.dup.freeze, root)
      end

      def open_document(td)
        uri = td["uri"]
        doc = Doc.new(td["text"].to_s, td["version"], td["languageId"], route_for(td["text"].to_s, uri))
        @lock.synchronize { @docs[uri] = doc }
        attach(uri, doc)
      end

      # Hands the document to its route as a fresh open.
      def attach(uri, doc)
        case doc.route
        when :compose then @compose.receive(open_message(uri, doc))
        when :none then publish_no_dsl(uri, doc)
        else
          child, started = acquire_child(doc.route) # a child that just started replays every document of its route, this one included
          if child
            touch(child)
            unless started
              send_to(child, open_message(uri, doc))
              request_pull_diagnostics(child, uri) if child.pull_diagnostics
            end
          else
            publish_empty(uri)
          end
        end
      end

      def change_document(message)
        td = message.dig("params", "textDocument") || {}
        uri = td["uri"]
        text = message.dig("params", "contentChanges")&.last&.fetch("text", nil)
        doc = @lock.synchronize { @docs[uri] }
        return unless doc && text

        doc.text = text
        doc.version = td["version"] || doc.version
        route = route_for(text, uri)
        if route != doc.route # the root keyword was edited: close it where it was and open it where it now belongs
          detach(uri, doc, nil)
          doc.route = route
          attach(uri, doc)
        elsif doc.route == :compose then @compose.receive(message)
        elsif doc.route == :none then publish_no_dsl(uri, doc)
        elsif child_route?(doc.route)
          child, started = acquire_child(doc.route)
          if child
            touch(child)
            unless started
              send_to(child, message)
              request_pull_diagnostics(child, uri) if child.pull_diagnostics
            end
          end
        end
      end

      def save_document(message)
        uri = message.dig("params", "textDocument", "uri")
        route = uri && @lock.synchronize { @docs[uri]&.route }
        if route == :compose
          @compose.receive(message)
        elsif child_route?(route) && (child = child_for(route))
          touch(child)
          send_to(child, message)
          request_pull_diagnostics(child, uri) if child.pull_diagnostics
        end
      end

      def close_document(uri, message)
        doc = @lock.synchronize do
          @pull_diag_latest.delete(uri)
          @docs.delete(uri)
        end
        return unless doc

        detach(uri, doc, message)
        reap_idle(doc.route) if doc.route.is_a?(Array)
      end

      def detach(uri, doc, message)
        message ||= { "jsonrpc" => "2.0", "method" => "textDocument/didClose", "params" => { "textDocument" => { "uri" => uri } } }
        if doc.route == :compose then @compose.receive(message)
        elsif child_route?(doc.route) && (child = @lock.synchronize { @children[doc.route] }) then send_to(child, message)
        end
      end

      def open_message(uri, doc)
        lang_id = if doc.language && !doc.language.to_s.empty?
                    doc.language
                  else
                    case External.language_for(uri)
                    when :rust then "rust"
                    when :markdown then "markdown"
                    else "ruby"
                    end
                  end
        { "jsonrpc" => "2.0", "method" => "textDocument/didOpen",
          "params" => { "textDocument" => { "uri" => uri, "languageId" => lang_id, "version" => doc.version || 0, "text" => doc.text } } }
      end

      def uri_of(message) = message.dig("params", "textDocument", "uri")

      def publish_empty(uri)
        write_client("jsonrpc" => "2.0", "method" => "textDocument/publishDiagnostics", "params" => { "uri" => uri, "diagnostics" => [] })
      end

      # A document no server takes: a `.rbst` file is told why (E-DSL-MISSING for a known uninstalled dialect, else
      # a warning on its first line); any other file gets nothing.
      def publish_no_dsl(uri, doc)
        message = uri.to_s.end_with?(".rbst") && Dialects.no_dsl(doc.text)
        return publish_empty(uri) unless message

        miss = Dialects.missing_dialect(doc.text)
        first = doc.text.lines.first.to_s.chomp
        range = { start: { line: 0, character: 0 }, end: { line: 0, character: [Position.to_lsp(first, first.bytesize + 1), 1].max } }
        diag = { range: range, severity: 2, source: "r2r", message: message }
        diag[:code] = "E-DSL-MISSING" if miss
        write_client("jsonrpc" => "2.0", "method" => "textDocument/publishDiagnostics",
                     "params" => { "uri" => uri, "diagnostics" => [diag] })
      end

      # Quick-fix code action for a `.rbst` file whose known dialect is not installed yet.
      def missing_dialect_actions(uri)
        doc = @lock.synchronize { @docs[uri] }
        return [] unless doc && uri.to_s.end_with?(".rbst")

        miss = Dialects.missing_dialect(doc.text) or return []
        [{ title: "Install dialect `#{miss[:gem]}`", kind: "quickfix", isPreferred: true,
           command: { title: "Install #{miss[:gem]}", command: "r2r.installDialect", arguments: [miss[:gem]] } }]
      end

      # Executes `r2r.installDialect` and immediately re-routes any open documents whose dialect is now available.
      def execute_command(message)
        params = message["params"] || {}
        unless params["command"] == "r2r.installDialect"
          reply(message["id"], nil)
          return
        end
        gem_name = Array(params["arguments"]).first.to_s
        begin
          result = @installer.call(gem_name)
          reroute_open_documents
          reply(message["id"], { installed: gem_name, loaded: result.is_a?(Hash) ? result[:loaded] : true })
        rescue StandardError => e
          write_client("jsonrpc" => "2.0", "id" => message["id"], "error" => { "code" => -32603, "message" => e.message })
        end
      end

      def change_configuration(message)
        settings = message.dig("params", "settings")
        touched = @external_config.apply_configuration(settings)
        unless touched.empty?
          @lock.synchronize do
            @failed_external.delete_if { |route, _| touched.include?(route.lang) }
          end
        end

        stale = @lock.synchronize do
          victims = @children.values.select do |c|
            next false unless c.external

            !@external_config.enabled?(c.external) || @external_config.command_for(c.external) != c.argv
          end
          victims.each { |c| @children.delete(c.route) }
          victims
        end
        stale.each { |child| stop_child(child, publish_empty_docs: true) }

        enforce_caps
        unaffected = live_children
        reroute_open_documents
        reap_idle_external
        @reaper_lock.synchronize { @reaper_cv.broadcast }

        unaffected.each { |child| send_to(child, message) }
      end

      def reroute_open_documents
        snapshot = @lock.synchronize { @docs.map { |uri, doc| [uri, doc] } }
        snapshot.each do |uri, doc|
          next_route = route_for(doc.text, uri)
          next if next_route == doc.route

          detach(uri, doc, nil)
          doc.route = next_route
          attach(uri, doc)
        end
      end

      # Stops a dialect child language server when no open document is routed to it anymore.
      def reap_idle(route)
        child = @lock.synchronize do
          next nil if @docs.each_value.any? { |d| d.route == route }

          @children.delete(route)
        end
        return unless child

        child.stopped_intentionally = true
        send_to(child, { "jsonrpc" => "2.0", "method" => "exit" })
        child.inbox.close
      rescue IOError, SystemCallError
        nil
      end

      # -- children -----------------------------------------------------------------------------------------

      def live_children = @lock.synchronize { @children.values }

      # Atomically returns `[child, started]` for `route`: `[existing, false]` if already live,
      # otherwise starts a new child (replaying its documents) and returns `[child, !child.nil?]`.
      def acquire_child(route)
        existing = @lock.synchronize { @children[route] }
        return [existing, false] if existing

        started_child = start_child(route)
        [started_child, !started_child.nil?]
      end

      # The child serving `route`, started (and replayed its documents) when there is none; nil when it cannot start.
      def child_for(route)
        acquire_child(route).first
      end

      def start_child(route)
        if route.is_a?(ExternalRoute)
          blocked = @lock.synchronize do
            f = @failed_external[route]
            f && (f.permanent || monotonic_now < f.retry_after)
          end
          return nil if blocked

          evict_for_new_external(route.lang)
          argv = route.argv
          spawn_opts = { err: :err }
          spawn_opts[:chdir] = route.root if route.root && File.directory?(route.root)
          init_params = external_init_params(route.root)
        else
          argv = route
          spawn_opts = { err: :err }
          init_params = @init_params
        end

        stdin, stdout, wait = Open3.popen2(*argv, **spawn_opts)
        stdin.binmode
        stdout.binmode
        now = monotonic_now
        child = Child.new(
          route, argv, stdin, wait, Mutex.new, false, [], next_id, Thread::Queue.new,
          route.is_a?(ExternalRoute) ? route.lang : nil,
          route.is_a?(ExternalRoute) ? route.root : nil,
          now, {}, false, nil, false, now
        )
        child.queue = @lock.synchronize { @docs.select { |_, doc| doc.route == route }.map { |uri, doc| open_message(uri, doc) } }
        @lock.synchronize { @children[route] = child }
        Thread.new { write_loop(child) }
        write_child(child, { "jsonrpc" => "2.0", "id" => child.init_id, "method" => "initialize", "params" => init_params })
        Thread.new { read_child(child, stdout) }
        child
      rescue Errno::ENOENT => e
        log("!!", "cannot start #{argv.join(' ')}: #{e.message}")
        if route.is_a?(ExternalRoute)
          @lock.synchronize { @failed_external[route] = Failure.new(true, 1, Float::INFINITY) }
        end
        nil
      rescue SystemCallError => e
        log("!!", "cannot start #{argv.join(' ')}: #{e.message}")
        record_external_spawn_failure(route) if route.is_a?(ExternalRoute)
        nil
      end

      def read_child(child, stdout)
        while (raw = Framing.read(stdout))
          log("<c", raw)
          from_child(child, JSON.parse(raw), raw)
        end
      rescue StandardError => e
        log("!!", "#{e.class}: #{e.message}")
      ensure
        child_gone(child)
      end

      def from_child(child, message, raw)
        method = message["method"]
        if method && message.key?("id") # a request of the child's own
          handle_child_request(child, message)
        elsif method
          @client.write(Framing.frame(raw))
        elsif message["id"] == child.init_id
          handle_child_initialized(child, message)
        elsif (pending = @lock.synchronize { @from_client.delete(message["id"]) })
          handle_child_reply(pending, message)
        end
      end

      def handle_child_request(child, message)
        case message["method"]
        when "workspace/configuration"
          items = message.dig("params", "items")
          result = items.is_a?(Array) ? Array.new(items.length) { {} } : []
          child.lock.synchronize { write_child(child, { "jsonrpc" => "2.0", "id" => message["id"], "result" => result }) }
        when "client/registerCapability", "client/unregisterCapability", "window/workDoneProgress/create"
          child.lock.synchronize { write_child(child, { "jsonrpc" => "2.0", "id" => message["id"], "result" => nil }) }
        else
          id = "r2r-#{next_id}"
          @lock.synchronize { @from_child[id] = [child, message["id"]] }
          write_client(message.merge("id" => id))
        end
      end

      def handle_child_initialized(child, message)
        caps = message.dig("result", "capabilities")
        caps = {} unless caps.is_a?(Hash)
        legend = caps.dig("semanticTokensProvider", "legend", "tokenTypes")

        short_circuited = []
        child.lock.synchronize do
          child.capabilities = caps
          child.pull_diagnostics = !caps["diagnosticProvider"].nil? && caps["diagnosticProvider"] != false
          child.token_legend = legend.is_a?(Array) ? legend : nil
          write_child(child, { "jsonrpc" => "2.0", "method" => "initialized", "params" => {} })
          child.queue.each do |queued|
            if short_circuit_queued?(child, queued)
              short_circuited << queued
            else
              write_child(child, queued)
            end
          end
          child.queue = []
          child.ready = true
          child.last_used = monotonic_now
        end

        short_circuited.each { |queued| finish_short_circuited(queued) }

        return unless child.pull_diagnostics

        uris = @lock.synchronize { @docs.select { |_, doc| doc.route == child.route }.keys }
        uris.each { |uri| request_pull_diagnostics(child, uri) }
      end

      def short_circuit_queued?(child, queued)
        return false unless child.external && queued.key?("id")

        if queued["method"] == "textDocument/semanticTokens/full"
          child.token_legend.nil? || child.token_legend.empty?
        elsif queued["method"] == "textDocument/documentSymbol" && child.external == :markdown
          !child.capabilities["documentSymbolProvider"]
        else
          false
        end
      end

      def finish_short_circuited(queued)
        pending = @lock.synchronize { @from_client.delete(queued["id"]) }
        return unless pending&.client_id

        reply_fallback_for_pending(pending)
      end

      def handle_child_reply(pending, message)
        case pending.kind
        when :pull_diagnostics
          is_latest = @lock.synchronize { @pull_diag_latest[pending.uri] == message["id"] && @docs.key?(pending.uri) }
          return unless is_latest

          result = message["result"]
          if result.is_a?(Hash) && result["kind"] == "full" && result["items"].is_a?(Array)
            write_client("jsonrpc" => "2.0", "method" => "textDocument/publishDiagnostics",
                         "params" => { "uri" => pending.uri, "diagnostics" => result["items"] })
          end
        when :semantic_tokens
          return unless pending.client_id

          if message["result"].is_a?(Hash) && message["result"]["data"].is_a?(Array)
            remapped = External.remap_semantic_tokens(message["result"]["data"], pending.child.token_legend)
            if remapped.empty?
              reply_fallback_for_pending(pending)
            else
              reply(pending.client_id, { data: remapped })
            end
          else
            reply_fallback_for_pending(pending)
          end
        when :document_symbol_md
          return unless pending.client_id

          if message.key?("error") || message["result"].nil?
            reply_fallback_for_pending(pending)
          else
            write_client(message.merge("id" => pending.client_id))
          end
        else
          write_client(message.merge("id" => pending.client_id)) if pending.client_id
        end
      end

      def reply_fallback_for_pending(pending)
        return unless pending.client_id

        if pending.kind == :semantic_tokens
          lang = External.language_for(pending.uri)
          if lang == :markdown || lang == :rust
            doc = @lock.synchronize { @docs[pending.uri] }
            tokens = if doc
                       lang == :markdown ? External.markdown_tokens(doc.text) : External.rust_tokens(doc.text)
                     end
            reply(pending.client_id, tokens ? { data: tokens } : nil)
          else
            reply(pending.client_id, nil)
          end
        elsif pending.kind == :document_symbol_md
          doc = @lock.synchronize { @docs[pending.uri] }
          reply(pending.client_id, doc ? External.markdown_symbols(doc.text, pending.uri) : nil)
        else
          reply(pending.client_id, nil)
        end
      end

      def request_pull_diagnostics(child, uri)
        return unless child && child.pull_diagnostics && child.ready

        id = next_id
        @lock.synchronize do
          @pull_diag_latest[uri] = id
          @from_client[id] = Pending.new(nil, child, :pull_diagnostics, uri)
        end
        send_to(child, {
          "jsonrpc" => "2.0",
          "id" => id,
          "method" => "textDocument/diagnostic",
          "params" => { "textDocument" => { "uri" => uri } }
        })
      end

      def child_gone(child)
        pendings, uris = @lock.synchronize do
          @children.delete(child.route) if @children[child.route].equal?(child)
          @from_child.delete_if { |_, (owner, _)| owner.equal?(child) }
          lost = @from_client.select { |_, pending| pending.child.equal?(child) }
          lost.each_key { |id| @from_client.delete(id) }
          [lost.values, @docs.select { |_, doc| doc.route == child.route }.keys]
        end
        if child.external && !@exit && !child.stopped_intentionally
          record_external_crash(child)
        end
        log("!!", "language server #{child.argv.join(' ')} ended") unless @exit || child.stopped_intentionally
        pendings.each { |pending| reply_fallback_for_pending(pending) if pending.client_id }
        uris.each { |uri| publish_empty(uri) } unless @exit || child.stopped_intentionally
        child.inbox.close
      rescue IOError, SystemCallError
        nil
      end

      def forward_request(child, message, client_id, kind: :forward, uri: nil)
        id = next_id
        @lock.synchronize { @from_client[id] = Pending.new(client_id, child, kind, uri) }
        send_to(child, message.merge("id" => id))
      end

      # -- external child lifecycle: caps, LRU eviction, idle reaper, circuit breaker -----------------------

      def evict_for_new_external(lang)
        lang_limit = @external_config.max_for(lang)
        global_limit = @external_config.max_external
        victims = @lock.synchronize do
          evicted = []
          same_lang = @children.values.select { |c| c.external == lang }
          while same_lang.size >= lang_limit
            victim = same_lang.min_by(&:last_used)
            break unless victim

            same_lang.delete(victim)
            @children.delete(victim.route)
            evicted << victim
          end

          all_ext = @children.values.select(&:external)
          while all_ext.size >= global_limit
            victim = all_ext.min_by(&:last_used)
            break unless victim

            all_ext.delete(victim)
            @children.delete(victim.route)
            evicted << victim
          end
          evicted
        end

        victims.each { |child| stop_child(child, publish_empty_docs: true) }
      end

      def enforce_caps
        victims = @lock.synchronize do
          evicted = []
          External::LANGUAGES.each do |lang|
            limit = @external_config.max_for(lang)
            same_lang = @children.values.select { |c| c.external == lang }
            while same_lang.size > limit
              victim = same_lang.min_by(&:last_used)
              break unless victim

              same_lang.delete(victim)
              @children.delete(victim.route)
              evicted << victim
            end
          end

          all_ext = @children.values.select(&:external)
          global_limit = @external_config.max_external
          while all_ext.size > global_limit
            victim = all_ext.min_by(&:last_used)
            break unless victim

            all_ext.delete(victim)
            @children.delete(victim.route)
            evicted << victim
          end
          evicted
        end

        victims.each { |child| stop_child(child, publish_empty_docs: true) }
      end

      def stop_child(child, publish_empty_docs: false)
        child.stopped_intentionally = true
        pendings, uris = @lock.synchronize do
          @children.delete(child.route) if @children[child.route].equal?(child)
          @from_child.delete_if { |_, (owner, _)| owner.equal?(child) }
          lost = @from_client.select { |_, pending| pending.child.equal?(child) }
          lost.each_key { |id| @from_client.delete(id) }
          doc_uris = publish_empty_docs ? @docs.select { |_, doc| doc.route == child.route }.keys : []
          [lost.values, doc_uris]
        end

        pendings.each { |pending| reply_fallback_for_pending(pending) if pending.client_id }
        uris.each { |uri| publish_empty(uri) } unless @exit

        shutdown_id = next_id
        child.lock.synchronize do
          write_child(child, { "jsonrpc" => "2.0", "id" => shutdown_id, "method" => "shutdown", "params" => nil })
          write_child(child, { "jsonrpc" => "2.0", "method" => "exit" })
        end
        child.inbox.close
        Thread.new do
          Process.kill("TERM", child.wait.pid) unless child.wait.join(2)
        rescue StandardError
          nil
        end
      rescue IOError, SystemCallError
        nil
      end

      def start_reaper
        @reaper_thread = Thread.new do
          loop do
            wait_secs = reaper_wait_seconds
            exiting = @reaper_lock.synchronize do
              @reaper_cv.wait(@reaper_lock, wait_secs) unless @exit
              @exit
            end
            break if exiting

            reap_idle_external
          end
        end
      end

      def reaper_wait_seconds
        idle = @external_config.idle_seconds
        return @reaper_interval unless idle && idle > 0

        [[@reaper_interval, idle / 2.0].min, 0.02].max
      end

      def stop_reaper
        @reaper_lock.synchronize do
          @exit = true
          @reaper_cv.broadcast
        end
        @reaper_thread&.join(2)
      end

      def reap_idle_external
        timeout = @external_config.idle_seconds
        return unless timeout && timeout > 0

        now = monotonic_now
        victims = @lock.synchronize do
          expired = @children.values.select { |c| c.external && c.ready && (now - c.last_used) >= timeout }
          expired.each { |c| @children.delete(c.route) }
          expired
        end
        victims.each { |child| stop_child(child, publish_empty_docs: true) }
      end

      def touch(child)
        now = monotonic_now
        child.last_used = now
        if child.external && child.ready && (now - child.started_at) >= HEALTHY_UPTIME_SECS
          @lock.synchronize { @failed_external.delete(child.route) }
        end
      end

      def record_external_crash(child)
        now = monotonic_now
        @lock.synchronize do
          prev = if child.ready && (now - child.started_at) >= HEALTHY_UPTIME_SECS
                   0
                 else
                   @failed_external[child.route]&.count || 0
                 end
          count = prev + 1
          @failed_external[child.route] =
            if count <= BACKOFFS.length
              Failure.new(false, count, now + BACKOFFS[count - 1])
            else
              Failure.new(true, count, Float::INFINITY)
            end
        end
      end

      def record_external_spawn_failure(route)
        now = monotonic_now
        @lock.synchronize do
          count = (@failed_external[route]&.count || 0) + 1
          @failed_external[route] =
            if count <= BACKOFFS.length
              Failure.new(false, count, now + BACKOFFS[count - 1])
            else
              Failure.new(true, count, Float::INFINITY)
            end
        end
      end

      def extract_workspace_root(params)
        return nil unless params.is_a?(Hash)

        if (root_uri = params["rootUri"]) && !root_uri.to_s.empty?
          Uri.to_path(root_uri)
        elsif (root_path = params["rootPath"]) && !root_path.to_s.empty?
          root_path.to_s
        elsif (folder_uri = params.dig("workspaceFolders", 0, "uri")) && !folder_uri.to_s.empty?
          Uri.to_path(folder_uri)
        end
      end

      def external_init_params(root)
        root_uri = Uri.of(root)
        @init_params.merge(
          "processId" => Process.pid,
          "rootPath" => root,
          "rootUri" => root_uri,
          "workspaceFolders" => [{ "uri" => root_uri, "name" => File.basename(root) }],
          "capabilities" => {
            "textDocument" => {
              "synchronization" => { "dynamicRegistration" => false, "didSave" => true },
              "publishDiagnostics" => {},
              "diagnostic" => { "dynamicRegistration" => false },
              "hover" => { "contentFormat" => %w[markdown plaintext] },
              "completion" => { "completionItem" => { "snippetSupport" => false } },
              "definition" => {},
              "references" => {},
              "documentSymbol" => { "hierarchicalDocumentSymbolSupport" => true },
              "semanticTokens" => {
                "requests" => { "full" => true },
                "tokenTypes" => Tokens::TYPES,
                "tokenModifiers" => [],
                "formats" => ["relative"]
              }
            },
            "workspace" => {
              "workspaceFolders" => true,
              "configuration" => true
            }
          }
        )
      end

      def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # The symbols of a composition file are asked of the server of one of its parts, its entry part first: a server
      # that shows a part in its composition (gpui_dsl's) answers for the whole of it. The part's file is told to that
      # server from the disk, once, when the editor has not opened it. Nothing when no part has a server.
      def compose_symbols(message, uri)
        path_of = ->(u) { @compose.send(:uri_to_path, u) }
        whole = Compose.outline(path_of.(uri))
        parts = whole ? whole[:parts].partition { |name, _, _| name == whole[:entry] }.flatten(1) : []
        parts.each do |_, file, _|
          next unless file && File.file?(file)

          text = File.read(file, encoding: "UTF-8")
          argv = route_for(text)
          child = child_for(argv) if argv.is_a?(Array)
          next unless child

          open = @lock.synchronize { @docs.keys.find { |u| path_of.(u) == file } }
          told = open || "file://#{file}"
          unless open
            doc = Doc.new(text, 0, "ruby", argv)
            @lock.synchronize { @docs[told] = doc }
            send_to(child, open_message(told, doc))
          end
          forward_request(child, message.merge("params" => { "textDocument" => { "uri" => told } }), message["id"])
          return
        end
        reply(message["id"], nil)
      end

      # The uri of the composition file in the folder a uri names (the first by name), or nil: the symbols of a
      # folder are those of its composition, whichever file the editor has in front.
      def composition_in(uri)
        dir = uri && @compose.send(:uri_to_path, uri)
        file = dir && File.directory?(dir) && Dir[File.join(dir, "*.rbst")].sort.find { |path| Compose.file?(path) }
        file && "file://#{file}"
      end

      # A response of the client's to a request a child made.
      def answer_child(message)
        child, id = @lock.synchronize { @from_child.delete(message["id"]) }
        send_to(child, message.merge("id" => id)) if child
      end

      def cancel(client_id)
        pending = @lock.synchronize { @from_client.find { |_, p| p.client_id == client_id } }
        return unless pending

        send_to(pending[1].child, { "jsonrpc" => "2.0", "method" => "$/cancelRequest", "params" => { "id" => pending[0] } })
      end

      # Straight to the child once it has answered `initialize`, else queued behind it.
      def send_to(child, message)
        child.lock.synchronize do
          if child.ready then write_child(child, message)
          else child.queue << message
          end
        end
      end

      def write_child(child, message)
        body = JSON.generate(message)
        log("c>", body)
        child.inbox << body unless child.inbox.closed?
      rescue ClosedQueueError
        nil
      end

      def write_loop(child)
        while (body = child.inbox.pop)
          child.stdin.write(Framing.frame(body))
          child.stdin.flush
        end
      rescue IOError, SystemCallError => e
        log("!!", "write to #{child.argv.join(' ')}: #{e.message}")
      ensure
        begin
          child.stdin.close unless child.stdin.closed?
        rescue IOError, SystemCallError
          nil
        end
      end

      def stop_children
        stop_reaper
        children = @lock.synchronize do
          all = @children.values
          @children.clear
          all
        end
        children.each do |child|
          child.stopped_intentionally = true
          child.lock.synchronize { write_child(child, { "jsonrpc" => "2.0", "method" => "exit" }) }
          child.inbox.close
          Process.kill("TERM", child.wait.pid) unless child.wait.join(2)
        rescue IOError, SystemCallError
          nil
        end
      end

      # -- the client ---------------------------------------------------------------------------------------

      def next_id = @lock.synchronize { @next_id += 1 }

      def reply(id, result) = write_client("jsonrpc" => "2.0", "id" => id, "result" => result)

      def write_client(hash)
        body = JSON.generate(hash)
        log("->", body)
        @client.write(Framing.frame(body))
      end

      def log(direction, text) = Framing.log(direction, text)
    end
  end
end
