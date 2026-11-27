# frozen_string_literal: true

require "json"
require "open3"
require_relative "framing"
require_relative "server"
require_relative "tokens"

module R2rCore
  module Lsp
    # `r2r lsp`: the one language server the editor starts for every DSL file, forwarding each file to the editor
    # server of its dialect. A BRIDGE: it exists until the editor itself routes a file to its dialect's server by the
    # file's root keyword, and it is kept small on purpose (no merging of answers, no per-feature logic).
    #
    # A document's route is decided from the root keyword of its text (Dialects.root_of) when it is opened, and again
    # when an edit changes it: `compose` is answered in-process by the composition Server, a root some dialect
    # registered with Dialects.register_lsp goes to that dialect's server (started on first use, one process per
    # server, given the client's `initialize` and then a replay of the open documents that route to it), anything else
    # gets null answers, and a `.rbst` file among them one warning that no DSL is declared for it (Dialects.no_dsl).
    # The one thing answered here for every `.rbst` document, whatever its route, is `textDocument/semanticTokens/full`
    # (Tokens): the colors come from the Ruby text alone. Requests to a child get fresh ids and its answers are mapped back; what the
    # child sends on its own (notifications, requests) passes through, requests with ids of the forwarder's making.
    # A child that dies is logged, its documents get empty diagnostics, and the next message for them restarts it.
    # Set R2R_LSP_LOG=FILE to log traffic.
    class Forwarder
      # What the composition Server and the dialect servers offer together (full sync, no save text).
      CAPABILITIES = {
        textDocumentSync: { openClose: true, change: 1, save: { includeText: false } },
        hoverProvider: true, definitionProvider: true, referencesProvider: true, documentSymbolProvider: true,
        inlayHintProvider: true, completionProvider: { triggerCharacters: [".", ":", "|", " "] },
        codeActionProvider: { codeActionKinds: ["quickfix"] },
        executeCommandProvider: { commands: ["r2r.installDialect"] },
        semanticTokensProvider: { legend: { tokenTypes: Tokens::TYPES, tokenModifiers: [] }, full: true }
      }.freeze

      Child = Struct.new(:argv, :stdin, :wait, :lock, :ready, :queue, :init_id, :inbox)
      Doc = Struct.new(:text, :version, :language, :route)
      Pending = Struct.new(:client_id, :child)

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

      def initialize(input, output, installer: nil)
        @input = input
        @input.binmode if @input.respond_to?(:binmode)
        @client = Writer.new(output)
        @compose = Server.new(nil, @client)
        @installer = installer || ->(gem_name) { Dialects::Catalog.install(gem_name) }
        @lock = Mutex.new # guards everything below that a child's reader thread also touches
        @children = {}   # argv => Child
        @docs = {}       # uri => Doc
        @from_client = {} # child-bound request id => Pending
        @from_child = {}  # client-bound request id => [Child, the child's own id]
        @next_id = 0
        @init_params = {}
        @exit = false
      end

      def run
        until @exit
          raw = Framing.read(@input) or break
          log("<-", raw)
          begin
            dispatch(JSON.parse(raw))
          rescue StandardError => e
            log("!!", "#{e.class}: #{e.message}\n#{e.backtrace.to_a.first(8).join("\n")}")
          end
        end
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
          reply(message["id"], { capabilities: CAPABILITIES, serverInfo: { name: "r2r", version: R2rCore::VERSION } })
        when "shutdown"
          live_children.each { |child| forward_request(child, message, nil) }
          reply(message["id"], nil)
        when "textDocument/semanticTokens/full"
          uri = uri_of(message).to_s
          doc = uri.end_with?(".rbst") ? @lock.synchronize { @docs[uri] } : nil # any other file is not Ruby text
          reply(message["id"], doc && { data: Tokens.data(doc.text) })
        when "workspace/executeCommand"
          execute_command(message)
        else
          route = (uri = uri_of(message)) && @lock.synchronize { @docs[uri]&.route }
          if route == :compose && message["method"] == "textDocument/documentSymbol" then compose_symbols(message, uri)
          elsif route == :compose then @compose.receive(message)
          elsif route.is_a?(Array) && (child = child_for(route)) then forward_request(child, message, message["id"])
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
        when "exit" then @exit = true
        when "textDocument/didOpen" then open_document(td)
        when "textDocument/didChange" then change_document(message)
        when "textDocument/didClose" then close_document(td["uri"], message)
        when "$/cancelRequest" then cancel(message.dig("params", "id"))
        else
          if (uri = td["uri"])
            route = @lock.synchronize { @docs[uri]&.route }
            if route == :compose then @compose.receive(message)
            elsif route.is_a?(Array) && (child = child_for(route)) then send_to(child, message)
            end
          else
            live_children.each { |child| send_to(child, message) } # workspace/didChangeConfiguration and the like
          end
        end
      end

      # -- documents ----------------------------------------------------------------------------------------

      def route_for(text)
        root = Dialects.root_of(text)
        return :none unless root
        return :compose if root == :compose
        # A fragment that names its DSL (`fragment dsl: :ui do`) goes to that DSL's server, or to none when it has none.
        if root == :fragment && (dsl = Dialects.fragment_dsl(text))
          return Dialects.lsp_for_dsl(dsl) || :none
        end

        Dialects.lsp_for(root) || :none
      end

      def open_document(td)
        doc = Doc.new(td["text"].to_s, td["version"], td["languageId"], route_for(td["text"].to_s))
        @lock.synchronize { @docs[td["uri"]] = doc }
        attach(td["uri"], doc)
      end

      # Hands the document to its route as a fresh open.
      def attach(uri, doc)
        case doc.route
        when :compose then @compose.receive(open_message(uri, doc))
        when :none then publish_no_dsl(uri, doc)
        else
          started = !live?(doc.route)
          child = child_for(doc.route) # a child that just started replays every document of its route, this one included
          send_to(child, open_message(uri, doc)) if child && !started
          publish_empty(uri) unless child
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
        route = route_for(text)
        if route != doc.route # the root keyword was edited: close it where it was and open it where it now belongs
          detach(uri, doc, nil)
          doc.route = route
          attach(uri, doc)
        elsif doc.route == :compose then @compose.receive(message)
        elsif doc.route == :none then publish_no_dsl(uri, doc)
        elsif doc.route.is_a?(Array)
          started = !live?(doc.route)
          child = child_for(doc.route)
          send_to(child, message) if child && !started
        end
      end

      def close_document(uri, message)
        doc = @lock.synchronize { @docs.delete(uri) }
        return unless doc

        detach(uri, doc, message)
        reap_idle(doc.route) if doc.route.is_a?(Array)
      end

      def detach(uri, doc, message)
        message ||= { "jsonrpc" => "2.0", "method" => "textDocument/didClose", "params" => { "textDocument" => { "uri" => uri } } }
        if doc.route == :compose then @compose.receive(message)
        elsif doc.route.is_a?(Array) && (child = @lock.synchronize { @children[doc.route] }) then send_to(child, message)
        end
      end

      def open_message(uri, doc)
        { "jsonrpc" => "2.0", "method" => "textDocument/didOpen",
          "params" => { "textDocument" => { "uri" => uri, "languageId" => doc.language || "ruby", "version" => doc.version || 0, "text" => doc.text } } }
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

      def reroute_open_documents
        snapshot = @lock.synchronize { @docs.map { |uri, doc| [uri, doc] } }
        snapshot.each do |uri, doc|
          next_route = route_for(doc.text)
          next if next_route == doc.route

          detach(uri, doc, nil)
          doc.route = next_route
          attach(uri, doc)
        end
      end

      # Stops a child language server when no open document is routed to it anymore.
      def reap_idle(route)
        child = @lock.synchronize do
          next nil if @docs.each_value.any? { |d| d.route == route }

          @children.delete(route)
        end
        return unless child

        send_to(child, { "jsonrpc" => "2.0", "method" => "exit" })
        child.inbox.close
      rescue IOError, SystemCallError
        nil
      end

      # -- children -----------------------------------------------------------------------------------------

      def live?(argv) = @lock.synchronize { @children.key?(argv) }

      def live_children = @lock.synchronize { @children.values }

      # The child serving `argv`, started (and replayed its documents) when there is none; nil when it cannot start.
      def child_for(argv)
        @lock.synchronize { @children[argv] } || start_child(argv)
      end

      def start_child(argv)
        stdin, stdout, wait = Open3.popen2(*argv, err: :err)
        stdin.binmode
        stdout.binmode
        child = Child.new(argv, stdin, wait, Mutex.new, false, [], next_id, Thread::Queue.new)
        child.queue = @lock.synchronize { @docs.select { |_, doc| doc.route == argv }.map { |uri, doc| open_message(uri, doc) } }
        @lock.synchronize { @children[argv] = child }
        Thread.new { write_loop(child) }
        write_child(child, { "jsonrpc" => "2.0", "id" => child.init_id, "method" => "initialize", "params" => @init_params })
        Thread.new { read_child(child, stdout) }
        child
      rescue SystemCallError => e
        log("!!", "cannot start #{argv.join(' ')}: #{e.message}")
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
          id = "r2r-#{next_id}"
          @lock.synchronize { @from_child[id] = [child, message["id"]] }
          write_client(message.merge("id" => id))
        elsif method
          @client.write(Framing.frame(raw))
        elsif message["id"] == child.init_id
          child.lock.synchronize do
            write_child(child, { "jsonrpc" => "2.0", "method" => "initialized", "params" => {} })
            child.queue.each { |queued| write_child(child, queued) }
            child.queue = []
            child.ready = true
          end
        elsif (pending = @lock.synchronize { @from_client.delete(message["id"]) }) && pending.client_id
          write_client(message.merge("id" => pending.client_id))
        end
      end

      def child_gone(child)
        pendings, uris = @lock.synchronize do
          @children.delete(child.argv) if @children[child.argv].equal?(child)
          @from_child.delete_if { |_, (owner, _)| owner.equal?(child) }
          lost = @from_client.select { |_, pending| pending.child.equal?(child) }
          lost.each_key { |id| @from_client.delete(id) }
          [lost.values, @docs.select { |_, doc| doc.route == child.argv }.keys]
        end
        log("!!", "language server #{child.argv.join(' ')} ended") unless @exit
        pendings.each { |pending| reply(pending.client_id, nil) if pending.client_id }
        uris.each { |uri| publish_empty(uri) } unless @exit
        child.inbox.close
      rescue IOError, SystemCallError
        nil
      end

      def forward_request(child, message, client_id)
        id = next_id
        @lock.synchronize { @from_client[id] = Pending.new(client_id, child) }
        send_to(child, message.merge("id" => id))
      end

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
        live_children.each do |child|
          send_to(child, { "jsonrpc" => "2.0", "method" => "exit" })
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
