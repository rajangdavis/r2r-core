# frozen_string_literal: true

module R2rCore
  # The pure header of one declaration (tool, params, binding, resource, command, model ...): what it is called, what
  # kind it is, the types of its fields and arguments, the names it refers to, and where its call sits. It is a value
  # computed from the declaration's own syntax node and nothing else, so two reads of the same node are equal and an
  # edit elsewhere in the file cannot change it. Everything that looks at OTHER declarations (a duplicate name, a
  # reference that must resolve, binding resolution) takes a header and runs after it, in the cross-reference pass.
  #
  # `refs` are names the declaration points at, as written (`{ params: "Greet", output: "Summary" }`): resolving them
  # is cross-reference work and never happens here. `span` is the location of the whole call.
  FieldHeader = Data.define(:name, :kind, :type, :line)
  Span = Data.define(:start_line, :start_column, :end_line, :end_column)

  DeclHeader = Data.define(:kind, :name, :fields, :refs, :span) do
    # The header of the declaration `node`. Fields and refs are plain values; the result is frozen.
    def self.of(kind, node, name, fields: [], refs: {})
      loc = node.location
      new(kind: kind, name: name, fields: fields.freeze, refs: refs.compact.freeze,
          span: Span.new(loc.start_line, loc.start_column, loc.end_line, loc.end_column))
    end

    # The [node, positional, keywords, block] of every DSL call directly inside `blk`, read once. A reader collects
    # them before it builds the header, then reuses them, so a block is walked a single time.
    def self.children(reader, blk, ctx)
      out = []
      reader.each_child(blk, ctx) { |*call| out << call }
      out
    end
  end
end
