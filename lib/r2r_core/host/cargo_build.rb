# frozen_string_literal: true

require "json"
require "open3"

# cargo build, with rustc's diagnostics in the generated src/main.rs translated to the DSL
# line that produced them. Emit writes the line ranges next to Cargo.toml (MAP).
# Granularity is one DSL declaration (a tool, a params block, a subprocess); code the
# compiler wrote on its own, and injected Rust files, keep rustc's own location. A range is of src/main.rs
# unless it names its "file" (a composed crate has one module file per part, R2rCore::Compose).
#
# Host-bound: `R2rCore.install(Dsl, :cargo_build, name: "dsl_name")` makes Dsl::CargoBuild; the map file is
# "<name>.map.json" and printed lines and errors start "<name>: ". The dialect supplies its own CompileError.
# A dialect that builds differently reopens Dsl::CargoBuild and redefines `subcommand` (the cargo words that
# stand for "build"); `run`'s `locked` carries any extra flags.
module CargoBuild
  NAME = R2R_PARAMS.fetch(:cargo_build).fetch(:name)
  MAP = "#{NAME}.map.json"

  module_function

  # The cargo words for `name`; plain by default.
  def subcommand(name, _release) = [name]

  # Returns true when cargo succeeds. Diagnostics go to `io`; cargo's own progress lines
  # (Compiling, Finished) are cargo's stderr and pass through untouched.
  # `command` (the cargo words, release included) replaces the dialect's own; a composed crate passes its own.
  def run(out, release: false, locked: [], io: $stderr, command: nil)
    map = load_map(out)
    argv = command ? [*command, "--message-format=json"] : ["cargo", *subcommand("build", release), *locked, "--message-format=json", *("--release" if release)]
    io.puts "#{NAME}: #{argv.join(' ')} (in #{out})"
    status = nil
    Open3.popen2(*argv, chdir: out) do |_stdin, stdout, wait|
      stdout.each_line { |line| report(line, map, io) }
      status = wait.value
    end
    status.success?
  rescue Errno::ENOENT
    raise CompileError.new(m = "#{NAME}: cargo not found on PATH", diagnostics: [R2rCore::Diagnostic.new(message: m, code: "E-TOOLCHAIN")])
  end

  def load_map(out)
    path = File.join(out, MAP)
    File.exist?(path) ? JSON.parse(File.read(path)) : { "source" => nil, "ranges" => [] }
  end

  RUSTC_SEVERITY = { "error" => :error, "warning" => :warning }.freeze

  # Translates one JSON line from cargo --message-format=json into an R2rCore::Diagnostic, or nil.
  def diagnostic(line, map)
    msg = JSON.parse(line)
    return nil unless msg["reason"] == "compiler-message"

    m = msg["message"]
    span = Array(m["spans"]).find { |s| s["is_primary"] }
    hit = span && locate(map, span["file_name"], span["line_start"])
    sev = RUSTC_SEVERITY.fetch(m["level"], :notice)
    code = m.dig("code", "code") || "E-RUSTC"
    if hit
      text = "#{m['message']} (in #{hit['what']}; generated #{span['file_name']}:#{span['line_start']})#{move_hint(m)}"
      R2rCore::Diagnostic.new(path: hit["dsl_file"] || map["source"], line: hit["dsl_line"], col: 1,
                              end_line: hit["dsl_line"], end_col: 2, severity: sev, code: code, message: text)
    elsif span
      R2rCore::Diagnostic.new(path: span["file_name"], line: span["line_start"], col: span["column_start"] || 1,
                              end_line: span["line_end"] || span["line_start"], end_col: span["column_end"] || 2,
                              severity: sev, code: code, message: "#{m['message']}#{move_hint(m)}")
    else
      R2rCore::Diagnostic.new(severity: sev, code: code, message: "#{m['message']}#{move_hint(m)}")
    end
  rescue JSON::ParserError
    nil
  end

  # One line of cargo's JSON stream. Only compiler messages are shown.
  def report(line, map, io)
    msg = JSON.parse(line)
    return unless msg["reason"] == "compiler-message"

    m = msg["message"]
    span = Array(m["spans"]).find { |s| s["is_primary"] }
    hit = span && locate(map, span["file_name"], span["line_start"])
    if hit
      io.puts "#{hit['dsl_file'] || map['source']}:#{hit['dsl_line']}: #{m['level']}: #{m['message']} " \
              "(in #{hit['what']}; generated #{span['file_name']}:#{span['line_start']})#{move_hint(m)}"
    end
    io.puts m["rendered"] if m["rendered"]
  rescue JSON::ParserError
    io.puts line
  end

  # A moved-value error (rustc E0382) is move semantics the DSL makes easy to hit: `x || default`
  # moves x, so reading x again on another path fails. Name the fix, since rustc's own help is
  # buried in the rendered text below.
  def move_hint(m)
    return "" unless m.dig("code", "code") == "E0382"

    "; a value is moved on one path and read on another: make both branches yield the same non-nil value, or clone it before the move"
  end

  def locate(map, file, line) = map["ranges"].find { |r| (r["file"] || "src/main.rs") == file && r["from"] <= line && line <= r["to"] }
end
