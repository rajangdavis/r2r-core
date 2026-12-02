# frozen_string_literal: true

# Configurable stand-in external language server for test_lsp_forwarder.rb.
# Flags:
#   --lang=NAME             (default: ext)
#   --pull-diag             advertise diagnosticProvider and answer textDocument/diagnostic
#   --semantic-tokens       advertise semanticTokensProvider with a custom legend
#   --handshake-requests    send workspace/configuration, client/registerCapability, window/workDoneProgress/create
#   --doc-symbol            advertise documentSymbolProvider
#   --no-doc-symbol         omit documentSymbolProvider
#   --log-file=PATH         append lifecycle events to PATH
#   --crash-immediately     exit(1) right away
require "json"

$stdout.binmode

opts = {
  lang: "ext",
  pull_diag: false,
  semantic_tokens: false,
  handshake_requests: false,
  doc_symbol: true,
  log_file: nil,
  crash_immediately: false
}

ARGV.each do |arg|
  case arg
  when /\A--lang=(.+)\z/ then opts[:lang] = Regexp.last_match(1)
  when "--pull-diag" then opts[:pull_diag] = true
  when "--semantic-tokens" then opts[:semantic_tokens] = true
  when "--handshake-requests" then opts[:handshake_requests] = true
  when "--doc-symbol" then opts[:doc_symbol] = true
  when "--no-doc-symbol" then opts[:doc_symbol] = false
  when /\A--log-file=(.+)\z/ then opts[:log_file] = Regexp.last_match(1)
  when "--crash-immediately" then opts[:crash_immediately] = true
  end
end

def log_event(opts, line)
  return unless opts[:log_file]

  File.open(opts[:log_file], "a") { |f| f.puts(line) }
end

if opts[:crash_immediately]
  log_event(opts, "crash:#{Process.pid}")
  exit 1
end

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

root_uri = nil
docs = {}
saves = Hash.new(0)
handshake_pending = {}
handshake_ok = !opts[:handshake_requests]
handshake_replies = 0
deferred = []

process_handshake_reply = lambda do |msg|
  expected = handshake_pending.delete(msg["id"])
  return unless expected

  valid = (expected == :config ? msg["result"] == [{}, {}] : msg["result"].nil?)
  handshake_replies += 1 if valid
  if handshake_pending.empty? && handshake_replies == 3
    handshake_ok = true
    log_event(opts, "handshake:ok:#{handshake_replies}")
  end
end

while (raw = deferred.shift || read_frame)
  message = raw.is_a?(Hash) ? raw : JSON.parse(raw)
  method = message["method"]

  if method.nil?
    process_handshake_reply.call(message)
    next
  end

  if !handshake_pending.empty? && method != "shutdown" && method != "exit"
    deferred << message
    next
  end

  case method
  when "initialize"
    root_uri = message.dig("params", "rootUri")
    log_event(opts, "init:#{root_uri}:#{Dir.pwd}")
    caps = {
      textDocumentSync: { openClose: true, change: 1, save: true },
      hoverProvider: true
    }
    caps[:documentSymbolProvider] = true if opts[:doc_symbol]
    caps[:diagnosticProvider] = { interFileDependencies: false, workspaceDiagnostics: false } if opts[:pull_diag]
    if opts[:semantic_tokens]
      caps[:semanticTokensProvider] = {
        legend: {
          tokenTypes: %w[keyword unmappedCustom struct lifetime macro field comment],
          tokenModifiers: []
        },
        full: true
      }
    end
    send_message(jsonrpc: "2.0", id: message["id"], result: { capabilities: caps })

  when "initialized"
    if opts[:handshake_requests]
      handshake_pending["hs-1"] = :config
      handshake_pending["hs-2"] = :nil
      handshake_pending["hs-3"] = :nil
      send_message(jsonrpc: "2.0", id: "hs-1", method: "workspace/configuration",
                   params: { items: [{ section: "rust-analyzer" }, { section: "editor" }] })
      send_message(jsonrpc: "2.0", id: "hs-2", method: "client/registerCapability",
                   params: { registrations: [{ id: "r1", method: "workspace/didChangeWatchedFiles" }] })
      send_message(jsonrpc: "2.0", id: "hs-3", method: "window/workDoneProgress/create",
                   params: { token: "tok-1" })
      until handshake_pending.empty?
        frame = read_frame or break
        msg = JSON.parse(frame)
        if msg["method"].nil?
          process_handshake_reply.call(msg)
        else
          deferred << msg
        end
      end
    end

  when "textDocument/didOpen"
    td = message.dig("params", "textDocument") || {}
    uri = td["uri"]
    docs[uri] = { text: td["text"].to_s, version: td["version"] || 1 }
    log_event(opts, "open:#{uri}")
    unless opts[:pull_diag]
      range = { start: { line: 0, character: 0 }, end: { line: 0, character: 1 } }
      send_message(jsonrpc: "2.0", method: "textDocument/publishDiagnostics",
                   params: { uri: uri, diagnostics: [{ range: range, severity: 2, source: opts[:lang], message: "ext #{opts[:lang]} opened root=#{root_uri}" }] })
    end

  when "textDocument/didChange"
    td = message.dig("params", "textDocument") || {}
    uri = td["uri"]
    text = message.dig("params", "contentChanges")&.last&.fetch("text", nil)
    docs[uri] = { text: text.to_s, version: td["version"] || 2 } if uri && text

  when "textDocument/didSave"
    uri = message.dig("params", "textDocument", "uri")
    saves[uri] += 1
    log_event(opts, "save:#{uri}:#{saves[uri]}")
    send_message(jsonrpc: "2.0", method: "window/logMessage", params: { type: 3, message: "ext saved #{uri} ##{saves[uri]}" })

  when "textDocument/diagnostic"
    uri = message.dig("params", "textDocument", "uri")
    ver = docs.dig(uri, :version) || 0
    range = { start: { line: 0, character: 0 }, end: { line: 0, character: 3 } }
    send_message(jsonrpc: "2.0", id: message["id"], result: {
      kind: "full",
      items: [{ range: range, severity: 1, source: "pull-#{opts[:lang]}", message: "pull diag v#{ver} saves=#{saves[uri]}" }]
    })

  when "textDocument/semanticTokens/full"
    # Legend: 0=keyword, 1=unmappedCustom, 2=struct, 3=lifetime, 4=macro, 5=field, 6=comment
    # Line 0: col 0 len 3 keyword (0), col 4 len 5 unmappedCustom (1), col 10 len 4 struct (2)
    # Line 1: col 2 len 2 unmappedCustom (1), col 6 len 3 lifetime (3), col 11 len 4 macro (4)
    send_message(jsonrpc: "2.0", id: message["id"], result: {
      data: [
        0, 0, 3, 0, 0,
        0, 4, 5, 1, 0,
        0, 6, 4, 2, 0,
        1, 2, 2, 1, 0,
        0, 4, 3, 3, 0,
        0, 5, 4, 4, 0
      ]
    })

  when "textDocument/documentSymbol"
    uri = message.dig("params", "textDocument", "uri")
    send_message(jsonrpc: "2.0", id: message["id"], result: [
      { name: "ext_sym:#{opts[:lang]}", kind: 12, location: { uri: uri, range: { start: { line: 0, character: 0 }, end: { line: 0, character: 1 } } } }
    ])

  when "textDocument/hover"
    uri = message.dig("params", "textDocument", "uri")
    send_message(jsonrpc: "2.0", id: message["id"], result: {
      contents: {
        kind: "plaintext",
        value: "lang=#{opts[:lang]} root=#{root_uri} pid=#{Process.pid} saves=#{saves[uri]} handshake=#{handshake_ok}"
      }
    })

  when "workspace/didChangeConfiguration"
    log_event(opts, "config")

  when "shutdown"
    log_event(opts, "shutdown:#{root_uri}")
    send_message(jsonrpc: "2.0", id: message["id"], result: nil)

  when "exit"
    log_event(opts, "exit:#{root_uri}")
    exit 0
  end
end
