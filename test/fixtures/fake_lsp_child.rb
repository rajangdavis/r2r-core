# frozen_string_literal: true

# A stand-in language server for test_lsp_forwarder.rb: answers `initialize`, answers `textDocument/hover` with the id it
# was sent (so a test sees the forwarder's id remapping), answers `textDocument/documentSymbol` with one symbol named by
# the uri asked about, and on didOpen sends a logMessage and publishes one diagnostic.
require "json"

$stdout.binmode

def read_frame
  length = nil
  loop do
    line = $stdin.gets("\n") or return nil
    line = line.chomp
    break if line.empty? && length

    length = Regexp.last_match(1).to_i if line =~ /\AContent-Length:\s*(\d+)/i
  end
  $stdin.read(length)
end

def send_message(hash)
  body = JSON.generate(hash)
  $stdout.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
  $stdout.flush
end

while (raw = read_frame)
  message = JSON.parse(raw)
  method = message["method"]
  case method
  when "initialize"
    send_message(jsonrpc: "2.0", id: message["id"], result: { capabilities: { hoverProvider: true } })
  when "textDocument/hover"
    send_message(jsonrpc: "2.0", id: message["id"], result: { contents: "child id #{message['id']}" })
  when "textDocument/documentSymbol"
    send_message(jsonrpc: "2.0", id: message["id"], result: [{ name: message.dig("params", "textDocument", "uri") }])
  when "textDocument/didOpen"
    uri = message.dig("params", "textDocument", "uri")
    send_message(jsonrpc: "2.0", method: "window/logMessage", params: { type: 3, message: "fake opened #{uri}" })
    range = { start: { line: 0, character: 0 }, end: { line: 0, character: 1 } }
    send_message(jsonrpc: "2.0", method: "textDocument/publishDiagnostics",
                 params: { uri: uri, diagnostics: [{ range: range, severity: 2, message: "fake diagnostic" }] })
  when "shutdown"
    send_message(jsonrpc: "2.0", id: message["id"], result: nil)
  when "exit"
    exit 0
  end
end
