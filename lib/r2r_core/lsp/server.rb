# frozen_string_literal: true

require "json"
require_relative "framing"

module R2rCore
  module Lsp
    # Language Server Protocol over stdio (Content-Length framed JSON-RPC, full text sync) for composition files:
    # the one R2rCore::Diagnostic a `compose` file's read raises is published, and its fixes are offered as quick fixes.
    # Only the first error is reported: Compose.read stops at it. Set R2R_LSP_LOG=FILE to log traffic and crashes.
    class Server
      def initialize(input, output)
        @input = input
        @output = output
        @documents = {}
        @exit = false
        [@input, @output].each { |io| io.binmode if io.respond_to?(:binmode) }
      end

      def run
        until @exit
          raw = read_frame or break
          log("<-", raw)
          begin
            handle(JSON.parse(raw))
          rescue StandardError => e
            log("!!", "#{e.class}: #{e.message}")
          end
        end
      end

      # One message from the client, parsed: what `run` does for each frame (the Forwarder calls it for composition files).
      def receive(message) = handle(message)

      private

      def handle(message)
        method = message["method"]
        params = message["params"] || {}
        if message.key?("id") && method
          send_message(jsonrpc: "2.0", id: message["id"], result: respond(method, params))
        elsif method
          notify(method, params)
        end
      end

      def respond(method, params)
        case method
        when "initialize"
          { capabilities: { textDocumentSync: 1, codeActionProvider: { codeActionKinds: ["quickfix"] } },
            serverInfo: { name: "r2r", version: R2rCore::VERSION } }
        when "textDocument/codeAction" then code_actions(params)
        end
      end

      def notify(method, params)
        uri = params.dig("textDocument", "uri")
        case method
        when "exit" then @exit = true
        when "textDocument/didOpen" then check(uri, params.dig("textDocument", "text"))
        when "textDocument/didChange" then check(uri, params["contentChanges"]&.last&.fetch("text"))
        when "textDocument/didSave" then check(uri, params["text"] || @documents[uri])
        when "textDocument/didClose"
          @documents.delete(uri)
          publish(uri, [])
        end
      end

      def check(uri, text)
        return if text.nil?

        @documents[uri] = text
        diagnostic = analyse(uri, text)
        publish(uri, diagnostic ? [Diagnostics.to_lsp(diagnostic, source: text)] : [])
      end

      # The Compose::Error's diagnostic, or nil: not a composition, a clean one, or an unexpected failure (logged).
      def analyse(uri, text)
        path = uri_to_path(uri)
        return nil unless Compose.file?(path, text)

        Compose.read(path, text)
        nil
      rescue Compose::Error => e
        e.diagnostic
      rescue StandardError => e
        log("!!", "#{e.class}: #{e.message}\n#{e.backtrace.to_a.first(10).join("\n")}")
        nil
      end

      def code_actions(params)
        uri = params.dig("textDocument", "uri")
        text = @documents[uri] or return []
        diagnostic = analyse(uri, text)
        return [] unless diagnostic

        shown = Diagnostics.to_lsp(diagnostic, source: text)
        return [] unless overlap?(shown[:range], params["range"])

        Diagnostics.code_actions(diagnostic, uri: uri, source: text, shown: shown)
      end

      def overlap?(shown, asked)
        pos = ->(p) { [p["line"] || p[:line], p["character"] || p[:character]] }
        (pos.(shown[:start]) <=> pos.(asked["end"])) <= 0 && (pos.(asked["start"]) <=> pos.(shown[:end])) <= 0
      end

      def uri_to_path(uri)
        uri.sub(%r{\Afile://[^/]*}, "").gsub(/(?:%\h\h)+/) { |m| [m.delete("%")].pack("H*").force_encoding(Encoding::UTF_8) }
      end

      def publish(uri, diagnostics)
        send_message(jsonrpc: "2.0", method: "textDocument/publishDiagnostics", params: { uri: uri, diagnostics: diagnostics })
      end

      def read_frame = Framing.read(@input)

      def send_message(hash)
        body = JSON.generate(hash)
        log("->", body)
        @output.write(Framing.frame(body))
        @output.flush
      end

      def log(direction, text) = Framing.log(direction, text)
    end
  end
end
