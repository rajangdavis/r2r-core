# frozen_string_literal: true

require "json"

module R2rCore
  module Lsp
    # The Content-Length framing of Language Server Protocol messages over a byte stream, and the R2R_LSP_LOG file
    # log: shared by the composition Server and the Forwarder.
    module Framing
      module_function

      # The next message body (a String) from `io`, or nil at end of input.
      def read(io)
        length = nil
        loop do
          line = io.gets("\n") or return nil
          line = line.chomp
          break if line.empty? && length

          length = Regexp.last_match(1).to_i if line =~ /\AContent-Length:\s*(\d+)/i
        end
        io.read(length)&.force_encoding(Encoding::UTF_8)
      end

      # `body` (JSON text) as one frame.
      def frame(body) = "Content-Length: #{body.bytesize}\r\n\r\n#{body}"

      def log(direction, text)
        path = ENV["R2R_LSP_LOG"]
        return if path.nil? || path.empty?

        File.open(path, "a") { |f| f.puts("#{Time.now.strftime('%H:%M:%S.%L')} #{direction} #{text}") }
      rescue SystemCallError
        nil
      end
    end
  end
end
