# frozen_string_literal: true

require "prism"

module R2rCore
  module Lsp
    # The semantic tokens of a DSL text (LSP `textDocument/semanticTokens/full`): what an editor colors it by. A DSL
    # file is Ruby text, so one reading serves every dialect: Prism's lexer says what is a comment, a string, a
    # number, a keyword, a constant, a variable or a symbol, and its parser says which words are calls without a
    # receiver, which is what a DSL statement is (`model`, `field`, `row`). No dialect is asked, so a word is
    # colored as a statement whether or not its dialect knows it.
    module Tokens
      # The legend: a token's kind is its place here.
      TYPES = %w[comment string number keyword type variable property symbol function].freeze

      KINDS = {
        "COMMENT" => "comment", "STRING_BEGIN" => "string", "STRING_CONTENT" => "string", "STRING_END" => "string",
        "HEREDOC_START" => "string", "HEREDOC_END" => "string", "CHARACTER_LITERAL" => "string", "REGEXP_BEGIN" => "string",
        "REGEXP_END" => "string", "LABEL_END" => "string", "CONSTANT" => "type", "INSTANCE_VARIABLE" => "variable",
        "CLASS_VARIABLE" => "variable", "GLOBAL_VARIABLE" => "variable", "LABEL" => "property"
      }.freeze
      PREFIXES = { "KEYWORD_" => "keyword", "EMBDOC_" => "comment", "INTEGER" => "number", "FLOAT" => "number", "PERCENT_" => "string" }.freeze

      module_function

      # Each token as [line, character, length, kind]: the line and the character from 0, the character and the
      # length in UTF-16 units, in the order of the text. A token over several lines is one token a line.
      def of(text)
        text = text.to_s
        lines = text.split("\n", -1)
        calls = call_starts(Prism.parse(text).value)
        out = []
        after_colon = nil # where a symbol's `:` ended: the token that starts there is the symbol's name
        Prism.lex(text).value.each do |token, _state|
          loc = token.location
          type = token.type.to_s
          kind = KINDS[type] || PREFIXES.find { |prefix, _| type.start_with?(prefix) }&.last
          kind = "symbol" if type == "SYMBOL_BEGIN" || after_colon == loc.start_offset
          kind ||= "function" if %w[IDENTIFIER METHOD_NAME].include?(type) && calls[loc.start_offset]
          after_colon = type == "SYMBOL_BEGIN" ? loc.start_offset + loc.length : nil
          next unless kind

          col = loc.start_column
          token.value.split("\n", -1).each_with_index do |piece, i|
            line = loc.start_line - 1 + i
            from = Position.to_lsp(lines[line], col + 1)
            length = Position.to_lsp(lines[line], col + piece.bytesize + 1) - from
            out << [line, from, length, kind] if length.positive?
            col = 0
          end
        end
        out.sort_by { |line, from, _, _| [line, from] } # a heredoc is lexed after the rest of the line that opens it
      end

      # The tokens as LSP sends them: five numbers a token, its line and character counted from the token before.
      def data(text)
        line = char = 0
        of(text).flat_map do |l, c, length, kind|
          delta = [l - line, l == line ? c - char : c, length, TYPES.index(kind), 0]
          line = l
          char = c
          delta
        end
      end

      # Where the name of each call without a receiver starts (a byte offset => true).
      def call_starts(node, out = {})
        queue = [node]
        while (n = queue.pop)
          out[n.message_loc.start_offset] = true if n.is_a?(Prism::CallNode) && n.receiver.nil? && n.message_loc
          queue.concat(n.compact_child_nodes)
        end
        out
      end
    end
  end
end
