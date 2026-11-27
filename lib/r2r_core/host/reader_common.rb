# frozen_string_literal: true

# The reader's call validation, shared by every dialect's Reader (`include ReaderCommon`): the walk of a block's
# DSL calls against SIG, the typed argument values, helper parameters and field defaults. It names the dialect's
# SIG, HELPER_TYPES, TYPES, SNAKE, RUST_KW, FILE_CHECKS and Body::OPT, so it is installed into the dialect
# (R2rCore.install(host, :reader_common)); the dialect's Reader supplies bad, nodename, note_declaration,
# field_type_expr, meta_literal and schema_literal.
module ReaderCommon
  # Yields (node, positional, keywords, block) for every DSL call directly inside blk.
  def each_child(blk, ctx)
    st = blk.body
    return unless st
    bad(st, "unsupported #{nodename(st)} in `#{ctx}` block", code: "E-READER") unless st.is_a?(Prism::StatementsNode)
    st.body.each do |n|
      p, k, b = call(n, ctx)
      yield n, p, k, b
    end
  end

  # Validates one call against SIG; returns [positional values, keyword values, block].
  def call(node, ctx)
    where = ctx == :top ? "the top level" : "`#{ctx}`"
    bad(node, "unsupported #{nodename(node)} in #{where} (only DSL calls are allowed)", code: "E-READER") unless node.is_a?(Prism::CallNode)
    sig = SIG[node.name] or bad(node, "unknown DSL call `#{node.name}` (valid in #{where}: #{calls_in(ctx).join(", ")})", word: node.name, from: calls_in(ctx), code: "E-READER")
    unless Array(sig[:in]).include?(ctx)
      bad(node, "`#{node.name}` is not allowed in #{where} (valid there: #{calls_in(ctx).join(", ")}); it belongs in #{Array(sig[:in]).map { |c| c == :top ? "the top level" : "`#{c}`" }.join(" or ")}", code: "E-READER")
    end
    bad(node.receiver, "`#{node.name}` takes no receiver", code: "E-READER") if node.receiver
    pos, kw = args(node, sig)
    note_declaration(node, pos, kw) if @types
    [pos, kw, block(node, sig)]
  end

  # The DSL calls allowed directly inside `ctx`.
  def calls_in(ctx) = SIG.select { |_, s| Array(s[:in]).include?(ctx) }.keys.map(&:to_s)

  # The call shape for error messages, e.g. `tool(name, params:, description:, [title:], ...)`: optional keywords are bracketed.
  def shape(name, sig)
    kws = sig[:kw].map { |k, (_, req)| req ? "#{k}:" : "[#{k}:]" }
    "#{name}(#{(sig[:names] + kws).join(", ")})"
  end

  # Refuses a reference to a params/output struct that was not declared above, listing what is.
  def undeclared(node, msg, name, declared)
    list = declared.empty? ? "none is declared above" : "declared above: #{declared.join(", ")}"
    bad(node, "#{msg} (#{list})", word: name, from: declared, code: "E-READER")
  end

  def args(node, sig)
    list = (node.arguments&.arguments || []).dup
    kwn = list.last.is_a?(Prism::KeywordHashNode) ? list.pop : nil
    unless list.size == sig[:pos].size
      bad(node, "`#{node.name}` takes #{sig[:pos].size} positional argument(s), got #{list.size}; expected `#{shape(node.name, sig)}`", code: "E-READER")
    end
    pos = list.zip(sig[:pos]).map { |n, want| value(n, want) }
    kw = {}
    (kwn ? kwn.elements : []).each do |el|
      ok = el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) && !el.value.is_a?(Prism::ImplicitNode)
      bad(el, "unsupported #{nodename(el)} in `#{node.name}` arguments (no **opts, no shorthand `key:`)", code: "E-READER") unless ok
      key = el.key.unescaped.to_sym
      spec = sig[:kw][key] or bad(el, "unknown keyword `#{key}:` for `#{node.name}` (allowed: #{sig[:kw].keys.join(', ')})", word: key, from: sig[:kw].keys, code: "E-READER")
      bad(el, "duplicate keyword `#{key}:`", code: "E-READER") if kw.key?(key)
      kw[key] = value(el.value, spec[0])
    end
    sig[:kw].each { |k, (_, req)| bad(node, "`#{node.name}` requires `#{k}:`", code: "E-READER") if req && !kw.key?(k) }
    [pos, kw]
  end

  def value(node, want)
    return field_type_expr(node) if want == :fieldtype
    return meta_literal(node) if want == :json
    return schema_literal(node) if want == :schema
    if want == :default
      # A field default: a scalar literal, or a flat list of them for a list field.
      return node.elements.map { |el| value(el, :lit) } if node.is_a?(Prism::ArrayNode)

      return value(node, :lit)
    end
    if want == :lit
      case node
      when Prism::IntegerNode, Prism::FloatNode then return node.value
      when Prism::StringNode then return node.unescaped
      when Prism::TrueNode then return true
      when Prism::FalseNode then return false
      else bad(node, "expected a string, number or true/false literal, got #{nodename(node)}", code: "E-READER")
      end
    end
    if want == :bool
      bad(node, "expected true or false, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::TrueNode) || node.is_a?(Prism::FalseNode)
      return node.is_a?(Prism::TrueNode)
    end
    if want == :num
      bad(node, "expected a number literal, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::IntegerNode) || node.is_a?(Prism::FloatNode)
      return node.value
    end
    if want == :uint
      bad(node, "expected a non-negative integer literal, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::IntegerNode) && !node.value.negative?
      return node.value
    end
    if want == :htypes
      bad(node, "expected an array of type symbols, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::ArrayNode)
      return node.elements.map { |el| value(el, HELPER_TYPES.keys).to_s }
    end
    if want == :helper_kw
      bad(node, "expected a hash literal `{ name: [type, required] }`, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::HashNode)
      out = {}
      node.elements.each do |el|
        bad(el, "unsupported #{nodename(el)} in `kw:` (use `name: [type, true]`)", code: "E-READER") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        k = el.key.unescaped
        bad(el, "keyword parameter `#{k}` must be snake_case and not a Rust keyword", code: "E-READER") if !k.match?(SNAKE) || RUST_KW.include?(k)
        bad(el, "duplicate keyword parameter `#{k}`", code: "E-READER") if out.key?(k.to_sym)
        arr = el.value
        bad(el, "keyword parameter `#{k}:` needs `[type, required]`, got #{nodename(arr)}", code: "E-READER") unless arr.is_a?(Prism::ArrayNode) && arr.elements.size == 2
        ty = value(arr.elements[0], HELPER_TYPES.keys)
        req = value(arr.elements[1], :bool)
        out[k.to_sym] = [ty, req]
      end
      return out
    end
    if want == :types
      bad(node, "expected an array of type symbols, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::ArrayNode)
      return node.elements.map { |el| value(el, TYPES.keys).to_s }
    end
    if want == :snakes
      bad(node, "expected an array of symbols such as %i[place look], got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::ArrayNode)
      return node.elements.map { |el| value(el, :snake) }
    end
    if want == :file_checks
      bad(node, "expected an array of check names such as %i[each_read], got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::ArrayNode)
      return node.elements.map { |el| value(el, FILE_CHECKS).to_s }
    end
    if want == :strs
      bad(node, "expected an array of string literals, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::ArrayNode)
      return node.elements.map { |el| value(el, :str) }
    end
    if want == :str
      # A squiggly heredoc (<<~) arrives as an InterpolatedStringNode whose parts are plain
      # StringNode lines. Real interpolation adds an EmbeddedStatementsNode part and is refused.
      if node.is_a?(Prism::InterpolatedStringNode) && node.parts.all?(Prism::StringNode)
        return node.parts.map(&:unescaped).join
      end

      bad(node, "expected a plain string literal, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::StringNode)
      return node.unescaped
    end
    bad(node, "expected a symbol literal, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::SymbolNode)
    s = node.unescaped
    if want == :snake || want == :camel
      shape = want == :snake ? "snake_case" : "CamelCase"
      bad(node, "`:#{s}` must be #{shape}", code: "E-READER") unless s.match?(want == :snake ? SNAKE : CAMEL)
      bad(node, "`:#{s}` is a Rust keyword", code: "E-READER") if RUST_KW.include?(s)
      s
    else
      bad(node, "`:#{s}` is not one of #{want.map(&:inspect).join(' ')}", word: s, from: want, code: "E-READER") unless want.include?(s.to_sym)
      s.to_sym
    end
  end

  def block(node, sig)
    b = node.block
    if sig[:block].nil?
      bad(b, "`#{node.name}` takes no block", code: "E-READER") if b
      return nil
    end
    bad(node, "`#{node.name}` needs a do ... end block", code: "E-READER") unless b
    bad(b, "unsupported #{nodename(b)} (a literal block is required)", code: "E-READER") unless b.is_a?(Prism::BlockNode)
    bad(b.parameters, "`#{node.name}` block takes no parameters", code: "E-READER") if sig[:block] == :decls && b.parameters
    b
  end

  # The positional and keyword parameters a helper block declares. Positional parameters come first, then
  # keyword ones: a required keyword has no default, an optional one a literal default. Optional or post
  # positional parameters, rest/keyword-rest/block parameters and block-locals are refused.
  def helper_params(blk, node)
    ps = blk.parameters
    return { pos: [], kw: [] } unless ps

    bad(ps, "unsupported #{nodename(ps)} as helper parameters", code: "E-READER") unless ps.is_a?(Prism::BlockParametersNode)
    bad(ps, "block-local variables are not allowed", code: "E-READER") unless ps.locals.empty?
    pn = ps.parameters
    return { pos: [], kw: [] } unless pn

    extra = [pn.optionals, pn.posts].any? { |x| !x.empty? } || pn.rest || pn.keyword_rest || pn.block
    bad(pn, "only required positional parameters and keyword parameters are allowed", code: "E-READER") if extra
    seen = []
    pos = pn.requireds.map do |r|
      bad(r, "unsupported #{nodename(r)} as a helper parameter", code: "E-READER") unless r.is_a?(Prism::RequiredParameterNode)
      bad(r, "parameter `#{r.name}` must be snake_case and not a Rust keyword", code: "E-READER") if !r.name.to_s.match?(SNAKE) || RUST_KW.include?(r.name.to_s)
      bad(r, "duplicate parameter `#{r.name}`", code: "E-READER") if seen.include?(r.name.to_s)
      seen << r.name.to_s
      r.name.to_s
    end
    kw = pn.keywords.map do |k|
      unless k.is_a?(Prism::RequiredKeywordParameterNode) || k.is_a?(Prism::OptionalKeywordParameterNode)
        bad(k, "unsupported #{nodename(k)} as a helper keyword parameter", code: "E-READER")
      end
      bad(k, "parameter `#{k.name}` must be snake_case and not a Rust keyword", code: "E-READER") if !k.name.to_s.match?(SNAKE) || RUST_KW.include?(k.name.to_s)
      bad(k, "duplicate parameter `#{k.name}`", code: "E-READER") if seen.include?(k.name.to_s)
      seen << k.name.to_s
      { name: k.name.to_s, node: k, default: k.is_a?(Prism::OptionalKeywordParameterNode) ? k.value : nil }
    end
    { pos: pos, kw: kw }
  end

  # A keyword parameter's default must be a literal of its declared type; a nil default is allowed only for
  # a nil-able type. Returns the Ruby literal the IR carries (nil means the default is nil, i.e. Rust None).
  def helper_default(node, tsym, kname)
    literals = [Prism::StringNode, Prism::IntegerNode, Prism::FloatNode, Prism::TrueNode, Prism::FalseNode,
                Prism::ArrayNode, Prism::NilNode]
    bad(node, "keyword parameter `#{kname}:` needs a literal default, got #{nodename(node)}", code: "E-READER") unless literals.any? { |k| node.is_a?(k) }
    nilable = tsym.to_s.end_with?("?")
    if node.is_a?(Prism::NilNode)
      bad(node, "keyword parameter `#{kname}:` is not nil-able, so its default cannot be nil", code: "E-READER") unless nilable
      return nil
    end
    base = nilable ? Body::OPT.fetch(HELPER_TYPES.fetch(tsym)) : HELPER_TYPES.fetch(tsym)
    case base
    when :string
      bad(node, "the default for keyword `#{kname}:` must be a string literal, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::StringNode)
      node.unescaped
    when :i32, :i64
      bad(node, "the default for keyword `#{kname}:` must be an integer literal, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::IntegerNode)
      node.value
    when :f64
      bad(node, "the default for keyword `#{kname}:` must be a number literal, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::IntegerNode) || node.is_a?(Prism::FloatNode)
      node.value
    when :bool
      bad(node, "the default for keyword `#{kname}:` must be true or false, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::TrueNode) || node.is_a?(Prism::FalseNode)
      node.is_a?(Prism::TrueNode)
    when :strs
      bad(node, "the default for keyword `#{kname}:` must be an array of string literals, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::ArrayNode) && node.elements.all? { |el| el.is_a?(Prism::StringNode) }
      node.elements.map(&:unescaped)
    when :i64s
      bad(node, "the default for keyword `#{kname}:` must be an array of integer literals, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::ArrayNode) && node.elements.all? { |el| el.is_a?(Prism::IntegerNode) }
      node.elements.map(&:value)
    when :f64s
      bad(node, "the default for keyword `#{kname}:` must be an array of number literals, got #{nodename(node)}", code: "E-READER") unless node.is_a?(Prism::ArrayNode) && node.elements.all? { |el| el.is_a?(Prism::IntegerNode) || el.is_a?(Prism::FloatNode) }
      node.elements.map(&:value)
    else
      bad(node, "keyword parameter `#{kname}:` of type :#{tsym} cannot have a literal default", code: "E-READER")
    end
  end

  DEFAULT_KINDS = { "string" => "a string", "i32" => "an integer", "i64" => "an integer", "f64" => "a number",
                    "bool" => "true or false" }.freeze
  # A list field's default is a literal list whose items are the field's element type; [] is allowed.
  LIST_DEFAULT_KINDS = {
    "string_list" => ["a list of strings, such as [\"a\", \"b\"]", ->(v) { v.is_a?(String) }],
    "i64_list" => ["a list of integers, such as [1, 2]", ->(v) { v.is_a?(Integer) && v.bit_length < 64 }],
    "f64_list" => ["a list of numbers, such as [1.5, 2]", ->(v) { v.is_a?(Numeric) }]
  }.freeze

  # The default of a :string_list, :i64_list or :f64_list field (rmcp-for-blender gap #15): an optional list was
  # otherwise `optional: true` plus `|| []` in every body that read it.
  def list_default(node, field, value)
    type = field["type"]
    words, item_ok = LIST_DEFAULT_KINDS.fetch(type)
    bad(node, "`default:` must be #{words} for the :#{type} field", code: "E-READER") unless value.is_a?(Array) && value.all?(&item_ok)
    bad(node, "`default:` has fewer items than `min_items:`", code: "E-READER") if field["min_items"] && value.size < field["min_items"]
    bad(node, "`default:` has more items than `max_items:`", code: "E-READER") if field["max_items"] && value.size > field["max_items"]
    field["default"] = value
  end

  # A default makes the field always present (so it is not nil-able in the body) and is advertised in the
  # schema. It has to be a value the field would accept, so it is checked against the other options.
  def field_default(node, field, value)
    type = field["type"]
    bad(node, "`default:` and `optional:` cannot be combined (a field with a default is always present)", code: "E-READER") if field["optional"]
    return list_default(node, field, value) if LIST_DEFAULT_KINDS.key?(type)

    bad(node, "`default:` applies to :string, :i32, :i64, :f64, :bool and :*_list fields, not :#{type}", code: "E-READER") unless DEFAULT_KINDS.key?(type)
    bad(node, "`default:` must be #{DEFAULT_KINDS[type]} for the :#{type} field, not a list", code: "E-READER") if value.is_a?(Array)
    ok = case type
         when "string" then value.is_a?(String)
         when "i32", "i64" then value.is_a?(Integer)
         when "f64" then value.is_a?(Integer) || value.is_a?(Float)
         else value == true || value == false
         end
    bad(node, "`default:` must be #{DEFAULT_KINDS[type]} for the :#{type} field", code: "E-READER") unless ok
    bad(node, "`default:` does not fit in an :i32 field", code: "E-READER") if type == "i32" && !(-2**31..2**31 - 1).cover?(value)
    bad(node, "`default:` is below `min:`", code: "E-READER") if field["min"] && value < field["min"]
    bad(node, "`default:` is above `max:`", code: "E-READER") if field["max"] && value > field["max"]
    bad(node, "`default:` is not above `exclusive_min:`", code: "E-READER") if field["exclusive_min"] && value <= field["exclusive_min"]
    bad(node, "`default:` is not below `exclusive_max:`", code: "E-READER") if field["exclusive_max"] && value >= field["exclusive_max"]
    bad(node, "`default:` is not a multiple of `multiple_of:`", code: "E-READER") if field["multiple_of"] && value % field["multiple_of"] != 0
    if value.is_a?(String)
      bad(node, "`default:` is shorter than `min_length:`", code: "E-READER") if field["min_length"] && value.length < field["min_length"]
      bad(node, "`default:` is longer than `max_length:`", code: "E-READER") if field["max_length"] && value.length > field["max_length"]
      bad(node, "`default:` is not one of the `enum:` values", code: "E-READER") if field["enum"] && !field["enum"].include?(value)
    end
    field["default"] = value
  end
end
