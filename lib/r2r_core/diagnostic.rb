# frozen_string_literal: true

require "json"

module R2rCore
  # The kernel's one error object: where (a path and a span), how bad, a stable code, what happened, text edits that
  # would fix it and other places that matter. Plain data; renderers turn it into text (rustc-like), a hash or JSON.
  # Lines and columns are 1-based and columns count characters, not bytes. `end_col` is one past the last character
  # (a half-open range, as an editor's range is), so a one-character token at column 5 has `end_col` 6.
  #
  #   fixes:   [{ line:, col:, end_line:, end_col:, replacement:, label: }]   text edits, normally over the offending token
  #   related: [{ path:, line:, col:, message: }]                             e.g. where the valid name is declared
  class Diagnostic < Struct.new(:path, :line, :col, :end_line, :end_col, :severity, :code, :message, :fixes, :related,
                                keyword_init: true)
    SEVERITIES = %i[error warning notice].freeze
    MAX_FIXES = 3

    def initialize(message:, code: nil, path: nil, line: nil, col: nil, end_line: nil, end_col: nil, severity: :error,
                   fixes: [], related: [])
      raise ArgumentError, "severity must be one of #{SEVERITIES.inspect}" unless SEVERITIES.include?(severity)

      super(path: path, line: line, col: col, end_line: end_line, end_col: end_col, severity: severity, code: code,
            message: message, fixes: fixes, related: related)
    end

    class << self
      # A Diagnostic at `at` of `source` (text or an array of lines). `at` is a Prism node, a Prism::Location, a line
      # number (the whole line) or nil (no span). The span is built here, in characters.
      def at(path, source, at, message:, code: nil, severity: :error, fixes: [], related: [])
        span = at && span(lines_of(source), at)
        new(path: path, severity: severity, code: code, message: message, fixes: fixes, related: related,
            **(span || {}))
      end

      # { line:, col:, end_line:, end_col: } of a node, a Prism::Location or a line number, in characters.
      def span(lines, at)
        return whole_line(lines, at) if at.is_a?(Integer)

        loc = at.respond_to?(:location) ? at.location : at
        { line: loc.start_line, col: chars(lines, loc.start_line, loc.start_column) + 1,
          end_line: loc.end_line, end_col: chars(lines, loc.end_line, loc.end_column) + 1 }
      end

      # One edit per candidate, over the same span, replacing the token with `prefix` + the candidate
      # (`prefix: ":"` for a symbol token). At most MAX_FIXES.
      def suggest_fixes(source, at, candidates, prefix: "")
        s = span(lines_of(source), at)
        candidates.first(MAX_FIXES).map do |c|
          s.merge(replacement: "#{prefix}#{c}", label: "rename to `#{c}`")
        end
      end

      # { line:, col:, end_line:, end_col: } of the first token at the start of a node or Prism::Location: from its
      # start column the run of [A-Za-z0-9_?!:@$.], else the rest of the line right-stripped; at least one character.
      def token_span(lines, at)
        loc = at.respond_to?(:location) ? at.location : at
        text = lines[loc.start_line - 1].to_s.chomp
        col = chars(lines, loc.start_line, loc.start_column)
        rest = text[col..].to_s
        token = rest[/\A[A-Za-z0-9_?!:@$.]+/] || rest.rstrip
        { line: loc.start_line, col: col + 1, end_line: loc.start_line, end_col: col + 1 + [token.size, 1].max }
      end

      def lines_of(source) = source.is_a?(Array) ? source : source.to_s.lines

      private

      def chars(lines, line, byte_col)
        text = lines[line - 1]
        return byte_col unless text

        text.byteslice(0, byte_col).to_s.scrub.size
      end

      def whole_line(lines, n)
        text = lines[n - 1].to_s.chomp
        { line: n, col: (text.index(/\S/) || 0) + 1, end_line: n, end_col: text.size + 1 }
      end
    end

    # The rustc-like rendering. `source_lines` are the lines of `path` (text or array); without them the snippet is left out.
    #
    #   error[E-COMPOSE-UNKNOWN-PART]: no part `deamon`
    #     --> app.rb:7:11
    #      |
    #    7 |     serve :deamon, :indexer
    #      |           ^^^^^^^
    #      = fix: serve :daemon, :indexer
    #      = note: `daemon` is declared at app.rb:3
    def to_text(source_lines = [])
      lines = self.class.lines_of(source_lines)
      out = ["#{severity}#{"[#{code}]" if code}: #{message}"]
      return out.join("\n") unless path

      width = line ? line.to_s.size : 1
      gutter = " " * (width + 2)
      out << "#{' ' * (width + 1)}--> #{path}#{":#{line}:#{col}" if line}"
      if line && (text = lines[line - 1])
        text = text.chomp
        stop = end_line == line ? end_col : text.size + 1
        out << "#{gutter}|"
        out << " #{line.to_s.rjust(width)} | #{text}"
        out << "#{gutter}| #{' ' * (col - 1)}#{'^' * [stop - col, 1].max}"
      end
      fixes.first(MAX_FIXES).each { |f| out << "#{gutter}= fix: #{fixed_line(lines, f)}" }
      related.each { |r| out << "#{gutter}= note: #{r[:message]} at #{r[:path]}:#{r[:line]}" }
      out.join("\n")
    end

    def to_json(*args) = to_h.to_json(*args)

    LSP_SEVERITY = { error: 1, warning: 2, notice: 3 }.freeze

    # The LSP Diagnostic (0-based lines, UTF-16 characters) over `source` (the text of `path`). No span: line 0, column 0.
    def to_lsp(source)
      lines = self.class.lines_of(source)
      out = { range: lsp_range(lines, line, col, end_line, end_col), severity: LSP_SEVERITY.fetch(severity),
              source: "r2r", message: message }
      out[:code] = code if code
      out[:relatedInformation] = related.map do |r|
        { location: { uri: "file://#{r[:path]}", range: lsp_range(lines_of_path(r[:path], lines), r[:line], r[:col], r[:line], r[:col]) },
          message: r[:message] }
      end unless related.empty?
      out
    end

    # One { title:, edit: { range:, newText: } } per fix, over `source`, for a code action.
    def lsp_fixes(source)
      lines = self.class.lines_of(source)
      fixes.map do |f|
        { title: f[:label], edit: { range: lsp_range(lines, f[:line], f[:col], f[:end_line], f[:end_col]), newText: f[:replacement].to_s } }
      end
    end

    private

    def lsp_range(lines, l, c, el, ec)
      return { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } } unless l

      { start: { line: l - 1, character: utf16(lines[l - 1], c) }, end: { line: el - 1, character: utf16(lines[el - 1], ec) } }
    end

    # Columns here count characters; Lsp::Position takes a byte column.
    def utf16(text, char_col)
      text = text.to_s
      Lsp::Position.to_lsp(text, text.chars.first(char_col - 1).join.bytesize + 1)
    end

    # Related notes in another file are placed at its start; in this file over its own lines.
    def lines_of_path(rel_path, lines) = rel_path == path ? lines : []

    # The source line of the edit with the edit applied, without its indentation.
    def fixed_line(lines, fix)
      text = lines[fix[:line] - 1].to_s.chomp
      return fix[:replacement].to_s.strip if fix[:end_line] != fix[:line]

      chars = text.chars
      chars[(fix[:col] - 1)...(fix[:end_col] - 1)] = fix[:replacement].to_s.chars
      chars.join.strip
    end
  end
end
