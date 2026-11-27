# frozen_string_literal: true

module R2rCore
  # The kernel's one compile error. `message` is the old one-string form ("FILE:LINE:COL: msg; did you mean ...",
  # a syntax error one row per line) because rmcp_dsl's and axum_dsl's tests and the language servers still read it;
  # that string goes away in a later slice, when `diagnostics` is all there is.
  class CompileError < StandardError
    attr_reader :suggestions

    def initialize(msg = nil, suggestions: [], diagnostics: nil)
      super(msg)
      @suggestions = suggestions
      @diagnostics = diagnostics
    end

    # The Diagnostics given, or one with no path and no code for a plain message.
    def diagnostics = @diagnostics || [Diagnostic.new(message: message, code: nil)]

    # The diagnostics as terminal text: each with the source lines of its path when that file can be read.
    def render
      diagnostics.map do |d|
        lines = d.path && File.file?(d.path) ? File.readlines(d.path, encoding: "UTF-8") : []
        d.to_text(lines)
      end.join("\n\n")
    end
  end

  # Shared diagnostics for a dialect's reader. The including module supplies `diag_file(node)` (the path to show) and `diag_code` (the
  # area's shared code, used when a `bad` call names none).
  module Diag
    def nodename(node) = node.class.name.split("::").last

    def diag_error_class = R2rCore::CompileError

    # `word:` is the misspelt name and `from:` the valid ones: the nearest are appended as "; did you mean
    # `x`?" and carried in CompileError#suggestions, and, when the word is written inside the node, as fixes.
    def bad(node, msg, code: nil, word: nil, from: nil)
      loc = node.location
      code ||= diag_code
      near = word && from ? Suggest.nearest_n(word, from) : []
      msg = "#{msg}; did you mean #{near.map { |n| "`#{n}`" }.join(" or ")}?" unless near.empty?
      path = diag_file(node)
      lines = loc.send(:source).source.lines
      d = Diagnostic.new(path: path, code: code, message: msg, fixes: word_fixes(lines, node, word, near),
                         **Diagnostic.token_span(lines, node))
      raise diag_error_class.new("#{path}:#{loc.start_line}:#{loc.start_column + 1}: #{msg}", suggestions: near,
                                 diagnostics: [d])
    end

    private

    # Edits replacing the first occurrence of `word` inside the node's own text; none when it is not written there.
    def word_fixes(lines, node, word, near)
      return [] if word.nil? || near.empty?

      word = word.to_s # a Prism name is a Symbol
      idx = node.slice.index(/(?<![A-Za-z0-9_])#{Regexp.escape(word)}(?![A-Za-z0-9_?!])/)
      return [] unless idx

      before = node.slice[0, idx]
      line = node.location.start_line + before.count("\n")
      col = before.include?("\n") ? before.size - before.rindex("\n") : Diagnostic.token_span(lines, node)[:col] + before.size
      near.first(Diagnostic::MAX_FIXES).map do |c|
        { line: line, col: col, end_line: line, end_col: col + word.size, replacement: c, label: "rename to `#{c}`" }
      end
    end
  end
end
