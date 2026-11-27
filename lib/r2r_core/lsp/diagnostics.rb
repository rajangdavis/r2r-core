# frozen_string_literal: true

require_relative "position"
require_relative "uri"

module R2rCore
  module Lsp
    # The one place the kernel's Diagnostic and CompileError become what an editor speaks: an LSP Diagnostic
    # (0-based lines, UTF-16 columns) and the CodeAction quick fixes its fixes offer. A dialect's server names
    # itself once (name:) and otherwise keeps its own positions.
    module Diagnostics
      module_function

      # `diag` as an LSP Diagnostic over `source` (the text of its file), labelled `name` in the editor.
      def to_lsp(diag, source:, name: "r2r")
        diag.to_lsp(source).merge(source: name)
      end

      # The quick-fix CodeActions offering each of the fixes of `diag` as a text edit of `uri`. `shown` is the
      # published LSP Diagnostic (to_lsp) the actions belong to, so an editor can attach them.
      def code_actions(diag, uri:, source:, shown: nil, kind: "quickfix")
        diag.lsp_fixes(source).each_with_index.map do |fix, i|
          action = { title: fix[:title], kind: kind, isPreferred: i.zero?,
                     edit: { changes: { uri => [fix[:edit]] } } }
          action[:diagnostics] = [shown] if shown
          action
        end
      end

      # Every diagnostic `error` carries, grouped by the URI it belongs to: `uri` for a diagnostic that names no file
      # or names `path` (the document being checked), else that file's own URI. `sources` (path => text) stands in
      # for disk, so an editor's open buffers are what a related file's range is measured in.
      def of_error(error, uri:, path: nil, sources: {}, name: "r2r")
        error.diagnostics.group_by { |d| d.path.nil? || d.path == path ? uri : Uri.of(d.path) }
             .transform_values { |diags| diags.map { |d| to_lsp(d, source: text_of(d.path, path, sources), name: name) } }
      end

      # Whether the LSP range `a` touches `b` (both {start: {line:, character:}, end: ...}, string or symbol keys).
      # A nil or empty `b` (the client asked about nothing) touches everything.
      def overlaps?(a, b)
        return true if b.nil? || b.empty?

        at = ->(point) { [point["line"] || point[:line], point["character"] || point[:character]] }
        first = ->(range) { range["start"] || range[:start] }
        last = ->(range) { range["end"] || range[:end] }
        (at.(first.(a)) <=> at.(last.(b))) <= 0 && (at.(first.(b)) <=> at.(last.(a))) <= 0
      end

      # A plain LSP Diagnostic from a dialect reader's own position: 1-based `line` and `col`/`end_col` BYTE
      # columns into `text` (the line's text). Use to_lsp for the kernel's Diagnostic, whose columns count characters.
      def from_position(text:, line:, col:, end_col:, severity:, message:, source:, code: nil, data: nil)
        out = { range: { start: { line: line - 1, character: Position.to_lsp(text, col) },
                         end: { line: line - 1, character: Position.to_lsp(text, end_col) } },
                severity: severity, source: source, message: message }
        out[:code] = code if code
        out[:data] = data if data
        out
      end

      # The text of `path` as the editor holds it (`sources`) or disk has it; the document's own comes from sources.
      def text_of(path, document_path, sources)
        return sources[document_path].to_s if path.nil? || path == document_path

        sources[path] || File.read(path, encoding: "UTF-8")
      rescue SystemCallError
        ""
      end
    end
  end
end
