# frozen_string_literal: true

require "json"
require_relative "framing"
require_relative "uri"

module R2rCore
  module Lsp
    # A minimal stdio language server for a document kind whose compiler publishes diagnostics: Content-Length
    # framed JSON-RPC 2.0 over stdin/stdout, full text sync, initialize/shutdown/exit,
    # didOpen/didChange/didSave/didClose, publishDiagnostics and textDocument/codeAction. It offers no other
    # feature on purpose. A dialect subclasses it and says only what one version of its document means:
    #
    #   analyse(uri, text)                 => what diagnostics reads (the dialect Analysis)
    #   diagnostics(uri, analysed)         => { document uri => [LSP Diagnostic], other uri => [...] }
    #   code_actions(uri, analysed, range) => [LSP CodeAction]
    #   server_info                        => { name:, version: }
    #
    # Everything else (framing, the protocol's messages, publishing and clearing, document tracking) stays here. Set
    # the variable named by `log_env` to a FILE to append the traffic to that file.
    class Session
      Document = Struct.new(:text, :version, :analysed)

      PARSE_ERROR = -32_700
      INTERNAL_ERROR = -32_603

      attr_reader :documents

      def initialize(input, output, log_env: "R2R_LSP_LOG")
        @input = input
        @output = output
        @log_env = log_env
        @documents = {} # uri => Document
        @foreign = {}   # uri => { other uri => true }: files this document's analysis published to
        @shutdown = false
        @exit = false
        [@input, @output].each { |io| io.binmode if io.respond_to?(:binmode) }
      end

      def run
        until @exit
          raw = Framing.read(@input) or break
          log("<-", raw)
          begin
            handle(JSON.parse(raw))
          rescue JSON::ParserError => e
            report("bad JSON: #{e.message}")
            send_message(jsonrpc: "2.0", id: nil, error: { code: PARSE_ERROR, message: "parse error" })
          end
        end
        log("==", @exit ? "stop: exit received" : "stop: input closed")
      end

      # One decoded message: a request is answered, a notification acted on. A failure is reported and, for a
      # request, answered with an error; it never takes the server down.
      def handle(message)
        return unless message.is_a?(Hash)

        method = message["method"]
        return if method.nil? # a response to us; this server sends no requests

        params = message["params"] || {}
        if message.key?("id")
          respond(message["id"], method, params)
        else
          notify(method, params)
        end
      rescue StandardError => e
        report("#{method}: #{e.class}: #{e.message}")
        send_message(jsonrpc: "2.0", id: message["id"], error: { code: INTERNAL_ERROR, message: e.message }) if message.key?("id")
      end

      def uri_to_path(uri) = Uri.to_path(uri)
      def path_to_uri(path) = Uri.of(path)

      private

      def respond(id, method, params)
        result =
          case method
          when "initialize" then initialize_result
          when "shutdown" then (@shutdown = true) && nil
          when "textDocument/codeAction" then actions(params)
          end
        send_message(jsonrpc: "2.0", id: id, result: result)
      end

      def notify(method, params)
        uri = params.dig("textDocument", "uri")
        case method
        when "exit" then @exit = true
        when "textDocument/didOpen"
          doc = params["textDocument"] || {}
          store(doc["uri"], doc["text"], doc["version"])
        when "textDocument/didChange"
          changes = Array(params["contentChanges"])
          text = changes.empty? ? nil : changes.last&.fetch("text", nil)
          store(uri, text, params.dig("textDocument", "version")) unless text.nil?
        when "textDocument/didSave"
          held = @documents[uri]
          store(uri, params["text"] || held&.text, held&.version)
        when "textDocument/didClose" then close(uri)
        when "workspace/didChangeWatchedFiles" then refresh
        end
      end

      def initialize_result
        { capabilities: { textDocumentSync: { openClose: true, change: 1, save: { includeText: false } },
                          codeActionProvider: { codeActionKinds: ["quickfix"] } },
          serverInfo: server_info }
      end

      # A document was opened, changed or saved: analyse its new text and publish what that said, plus the files
      # its analysis had something to say about (a binding, a fragment). A file that had diagnostics and has none
      # now is cleared, unless it is open and publishes its own.
      def store(uri, text, version)
        return if uri.nil? || text.nil?

        analysed = analyse(uri, text)
        @documents[uri] = Document.new(text, version, analysed)
        groups = diagnostics(uri, analysed)
        publish(uri, groups.fetch(uri, []), version)
        now = groups.keys.reject { |other| other == uri }
        (@foreign[uri] || {}).each_key { |other| publish(other, []) unless now.include?(other) || @documents.key?(other) }
        @foreign[uri] = now.to_h { |other| [other, true] }
      end

      def close(uri)
        @documents.delete(uri)
        (@foreign.delete(uri) || {}).each_key { |other| publish(other, []) unless @documents.key?(other) }
        publish(uri, [])
      end

      # A file changed on disk without passing through an open document: re-analyse every open one.
      def refresh
        @documents.to_a.each { |uri, doc| store(uri, doc.text, doc.version) }
      end

      def actions(params)
        uri = params.dig("textDocument", "uri")
        held = @documents[uri]
        held ? code_actions(uri, held.analysed, params["range"]) : []
      end

      def publish(uri, diagnostics, version = nil)
        return if uri.nil?

        params = { uri: uri, diagnostics: diagnostics }
        params[:version] = version if version
        send_message(jsonrpc: "2.0", method: "textDocument/publishDiagnostics", params: params)
      end

      def send_message(hash)
        body = JSON.generate(hash)
        log("->", body)
        @output.write(Framing.frame(body))
        @output.flush
      end

      def report(text) = warn("#{server_info[:name]} lsp: #{text}")

      def log(direction, text)
        path = ENV[@log_env]
        return if path.nil? || path.empty?

        File.open(path, "a") { |f| f.puts("#{Time.now.strftime("%H:%M:%S.%L")} #{direction} #{text}") }
      rescue SystemCallError
        nil
      end

      # -- what a document means; a subclass says -------------------------------------------------------

      def server_info = { name: "r2r", version: R2rCore::VERSION }

      # What one version of one document means, handed back to diagnostics and code_actions.
      def analyse(_uri, text) = text

      # The LSP Diagnostics of an analysed document, by the URI they belong to. The document's own are under its
      # `uri`; an empty hash means nothing to show for anything.
      def diagnostics(_uri, _analysed) = {}

      # The LSP CodeActions of an analysed document that touch the request's range (nil: all of them).
      def code_actions(_uri, _analysed, _range) = []
    end
  end
end
