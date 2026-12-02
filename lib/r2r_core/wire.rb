# frozen_string_literal: true

require "digest"

module R2rCore
  # The canonical wire codec for records (codec r2r1), compiled from the field hash every dialect already has:
  #   { "name" => "Note", "fields" => [{ "name" => "id", "type" => "i64" }, { "name" => "body", "type" => "string?" }, ...] }
  # Nothing is encoded in Ruby: this computes the fingerprint and emits Rust (the struct plus encode/decode/frames),
  # which leans on wire/runtime.rs (`Wire.runtime`).
  #
  # Types on the wire: string i32 i64 f64 bool string_list i64_list f64_list, each possibly optional (`"optional" => true`,
  # a `?` suffix on the type or `opt<type>`; all three mean the same). Also supports nested records (`User`), `list(User)` and
  # `map(V)` (string keys; V a scalar, a list type or a record), for records passed in `records` (name => record hash).
  # Any other type is refused: "not on the wire yet". Nesting deeper than MAX_DEPTH is refused. A record cycle (a record
  # that reaches itself, directly or A > B > A) is allowed only when a field on it declares `max_depth: N` (integer
  # 1..=1024: the cycle nests at most N records deep, the record itself being 1); decode refuses a deeper payload with the
  # field path. `max_depth` is valid only on a field whose type reaches a record on a cycle. In Rust a direct reference to
  # a record on a cycle is a `Box` (lists and maps stay Vec/BTreeMap); a cycle with no optional, list or map field on
  # it cannot hold a finite value and is refused. The MAX_DEPTH chain limit does not count the recursive edges.

  # Constraints (Laws::Domain keys min max enum min_length max_length min_items max_items) are checked on decode; they
  # apply to elements (lists) and values (maps); `pattern` is refused (no regex in the std-only runtime).
  #
  # Shape text (what the fingerprint hashes), one exact grammar:
  #   shape := "r2r1;" record     record := Name "{" field ("," field)* "}"     field := name ":" type "?"? ("@" N)?
  #   type := scalar | list_type | record | "list(" record ")" | "map(" (scalar | list_type | record) ")"
  #   record (inside a type) may also be a back reference "^" k to an enclosing record on the path (k levels up, 1 = the
  #   record holding the field), which is how a cycle is written instead of expanding it; "@" N is the field's max_depth.
  #   e.g. r2r1;Key{name:string,next:^1?@8}   r2r1;A{b:B{a:^2?@4}}

  # (a nested record is written in full: r2r1;Note{id:i64,author:User{name:string},by:map(i64)})
  # fields in declaration order, `?` after the type when optional; constraints and defaults are not part of it.
  # e.g. r2r1;Note{id:i64,body:string?,tags:string_list}. The fingerprint is the first 8 bytes of SHA-256 of the shape
  # text, as 16 lowercase hex digits.
  module Wire
    SCALARS = { "string" => "String", "i32" => "i32", "i64" => "i64", "f64" => "f64", "bool" => "bool" }.freeze
    LISTS = { "string_list" => "string", "i64_list" => "i64", "f64_list" => "f64" }.freeze
    MIN_BYTES = { "string" => 1, "i32" => 1, "i64" => 1, "f64" => 8, "bool" => 1 }.freeze # smallest encoded item
    MAX_DEPTH = 8 # records nest at most this deep (the record itself is depth 1)
    # The Laws::Domain constraint keys, by what they apply to. `pattern` is refused: the runtime is std-only, no regex.
    STRING_KEYS = %w[enum min_length max_length].freeze
    NUMBER_KEYS = %w[min max].freeze
    ITEM_KEYS = %w[min_items max_items].freeze
    CONSTRAINTS = (STRING_KEYS + NUMBER_KEYS + ITEM_KEYS + ["pattern"]).freeze

    module_function

    # Whether a type name is on the wire. `records` (name => record hash) are the records a field may nest.
    def on_wire?(type, records = {}) = !parse_type(type.to_s, records).nil?

    # The type as a tree: [:scalar, t] [:list, "i64_list"] [:record, N] [:rlist, N] [:map, tree]; nil when off the wire.
    def parse_type(type, records)
      return [:scalar, type] if SCALARS.key?(type)
      return [:list, type] if LISTS.key?(type)

      if (m = type.match(/\Alist\((.+)\)\z/))
        [:rlist, m[1]] if records.key?(m[1])
      elsif (m = type.match(/\Amap\((.+)\)\z/))
        inner = parse_type(m[1], records)
        [:map, inner] if inner && %i[scalar list record].include?(inner[0])
      elsif records.key?(type)
        [:record, type]
      end
    end

    # [[name, tree, optional, constraints], ...] with the optional spellings folded; refuses what is not on the wire.
    def fields(record, records = {})
      name = record["name"] or raise ArgumentError, "wire: the record has no name"
      list = record["fields"] || []
      raise ArgumentError, "wire: #{name} has no fields" if list.empty?

      list.map do |f|
        type = f["type"].to_s
        optional = f["optional"] ? true : false
        if type.end_with?("?")
          type = type.chomp("?")
          optional = true
        elsif (m = type.match(/\Aopt<(.+)>\z/))
          type = m[1]
          optional = true
        end
        tree = parse_type(type, records)
        unless tree
          raise ArgumentError, "#{name}.#{f['name']}: type `#{f['type']}` is not on the wire yet " \
                               "(on the wire: #{(SCALARS.keys + LISTS.keys).join(' ')}, list(Record), map(V), nested records)"
        end
        [f["name"].to_s, tree, optional, constraints(name, f, tree, records)]
      end
    end

    # The Laws::Domain constraint keys the field carries; each must apply to the field's type.
    def constraints(rec, field, tree, records = {})
      at = "#{rec}.#{field['name']}"
      c = field.slice(*CONSTRAINTS).reject { |_, v| v.nil? }
      c.merge!(max_depth(at, rec, field["max_depth"], tree, records)) unless field["max_depth"].nil?
      if c.key?("pattern")
        raise ArgumentError, "#{at}: `pattern:` is not on the wire: the std-only runtime has no regex (use enum:, min_length:, max_length:)"
      end

      ok = applicable(tree)
      c.each_key do |k|
        next if ok.include?(k) || k == "max_depth"

        raise ArgumentError, "#{at}: `#{k}:` does not apply to #{tree[0] == :scalar ? tree[1] : "a #{tree[0]} field"} " \
                             "(it takes: #{ok.empty? ? 'no constraints' : ok.join(' ')})"
      end
      c
    end

    # `max_depth: N` (integer 1..=1024) bounds a record cycle; it is valid only on a field that reaches a record on one.
    def max_depth(at, rec, n, tree, records)
      unless n.is_a?(Integer) && (1..1024).cover?(n)
        raise ArgumentError, "#{at}: `max_depth:` is #{n.inspect}, not an integer from 1 to 1024"
      end
      unless (target = target_of(tree)) && cyclic?(rec, target, records)
        raise ArgumentError, "#{at}: `max_depth:` applies only to a field whose type reaches a record on a cycle " \
                             "(a record that contains itself, directly or through other records)"
      end
      { "max_depth" => n }
    end

    # The record a tree names (a record, a list(Record), or a map of one); nil for scalars and lists.
    def target_of(tree)
      case tree[0]
      when :record, :rlist then tree[1]
      when :map then target_of(tree[1])
      end
    end

    # Whether a field of record `owner` that names `target` sits on a cycle: target is owner or reaches it.
    def cyclic?(owner, target, records)
      seen = []
      todo = [target]
      until todo.empty?
        t = todo.pop
        return true if t == owner
        next if seen.include?(t)

        seen << t
        (records.fetch(t)["fields"] || []).each do |f|
          type = f["type"].to_s.chomp("?")
          type = Regexp.last_match(1) if type =~ /\Aopt<(.+)>\z/
          if (m = parse_type(type, records)) && (n = target_of(m))
            todo << n
          end
        end
      end
      false
    end

    # A direct (not through list/map) reference to a record on a cycle is boxed in Rust.
    def boxed?(owner, tree, records) = tree[0] == :record && cyclic?(owner, tree[1], records)

    # The constraint keys a type takes; a list or map applies the element keys to its elements or values.
    def applicable(tree)
      case tree[0]
      when :scalar then { "string" => STRING_KEYS, "bool" => [] }.fetch(tree[1], NUMBER_KEYS)
      when :list then ITEM_KEYS + applicable([:scalar, LISTS.fetch(tree[1])])
      when :rlist then ITEM_KEYS
      when :map then applicable(tree[1])
      else []
      end
    end

    # The shape text of a record (without the codec prefix), validating the whole tree; `order` collects the records
    # nested first, the record itself last. Recursion and nesting deeper than MAX_DEPTH are refused by name.
    # `edges[i]` is the field that led into `stack[i]` ({esc: can be empty, bounded: has max_depth}); nil for the root.
    def walk(record, records, stack, order, edges = [nil])
      fs = fields(record, records)
      name = record["name"]
      stack += [name]
      if stack.size > MAX_DEPTH
        raise ArgumentError, "wire: #{stack.join(' > ')} is past the nesting depth limit (#{MAX_DEPTH})"
      end

      body = fs.map do |n, tree, opt, c|
        edge = { esc: opt, bounded: c.key?("max_depth") }
        "#{n}:#{tree_shape(tree, records, stack, order, edges, edge)}#{'?' if opt}#{"@#{c['max_depth']}" if c.key?('max_depth')}"
      end.join(",")
      order << record unless order.any? { |r| r["name"] == name }
      "#{name}{#{body}}"
    end

    def tree_shape(tree, records, stack, order, edges, edge)
      case tree[0]
      when :scalar, :list then tree[1]
      when :record then descend(tree[1], records, stack, order, edges, edge)
      when :rlist then "list(#{descend(tree[1], records, stack, order, edges, edge.merge(esc: true))})"
      when :map then "map(#{tree_shape(tree[1], records, stack, order, edges, edge.merge(esc: true))})"
      end
    end

    # A record named by a field: expanded in full, or `^k` when it is on the path already (a cycle, checked here).
    def descend(name, records, stack, order, edges, edge)
      if (i = stack.index(name))
        close_cycle(stack, i, edges, edge)
        return "^#{stack.size - i}"
      end
      walk(records.fetch(name), records, stack, order, edges + [edge])
    end

    # The path `stack[i..]` is closed by `edge`: it needs a max_depth field, and a field that can be empty.
    def close_cycle(stack, i, edges, edge)
      path = (stack.drop(i) + [stack[i]]).join(" > ")
      on = edges.drop(i + 1) + [edge]
      unless on.any? { |e| e[:bounded] }
        raise ArgumentError, "wire: #{stack[i]} is recursive (#{path}): add `max_depth:` to a field on the cycle"
      end
      return if on.any? { |e| e[:esc] }

      raise ArgumentError, "wire: #{path} cannot hold a finite value: every field on the cycle is required " \
                           "(make one optional, or a list or map)"
    end

    def shape(record, records = {}) = "r2r1;" + walk(record, records, [], [])

    def fingerprint(record, records = {}) = Digest::SHA256.hexdigest(shape(record, records))[0, 16]

    def runtime = File.read(File.join(__dir__, "wire", "runtime.rs"), encoding: "UTF-8")

    # The structs and their codec impls, as Rust source: nested records first. Needs `runtime` in scope as the module `wire`.
    def emit(record, records = {})
      order = []
      walk(record, records, [], order)
      order.map { |r| emit_one(r, records) }.join("\n")
    end

    def emit_one(record, records)
      name = record["name"]
      fs = fields(record, records)
      bytes = fingerprint(record, records).scan(/../).map { |b| "0x#{b}" }.join(", ")
      lines = ["#[derive(Debug, Clone, PartialEq)]", "pub struct #{name} {"]
      fs.each { |n, t, o, _| lines << "    pub #{n}: #{rust_type(t, o, boxed?(name, t, records))}," }
      lines += ["}", "", "impl #{name} {", "    pub const FINGERPRINT: [u8; 8] = [#{bytes}];", "",
                "    pub fn encode(&self) -> Vec<u8> {", "        let mut o = Vec::new();", "        self.put_into(&mut o);",
                "        o", "    }", "", "    pub fn put_into(&self, o: &mut Vec<u8>) {"]
      fs.each { |n, t, o, _| lines << "        #{encode_field(n, t, o)}" }
      lines += ["    }", "",
                "    pub fn decode(b: &[u8]) -> Result<Self, wire::Fault> {", "        let mut r = wire::Reader::new(b);",
                "        let v = Self::read_from(&mut r, \"\")?;", "        if r.remaining() != 0 {",
                "            return Err(wire::Fault::Trailing { extra: r.remaining() });", "        }", "        Ok(v)", "    }", "",
                "    /// Reads one value off `r`; `p` is the path of this record in the payload (empty at the top).",
                "    pub fn read_from(r: &mut wire::Reader, p: &str) -> Result<Self, wire::Fault> {",
                "        Self::read_in(r, p, &mut wire::Depth::new())", "    }", "",
                "    /// `read_from` inside a decode that counts the `max_depth` fields on its path in `dp`.",
                "    #[allow(unused_variables)]",
                "    pub fn read_in(r: &mut wire::Reader, p: &str, dp: &mut wire::Depth) -> Result<Self, wire::Fault> {"]
      fs.each { |n, t, o, c| lines << "        let f_#{n} = #{decode_field(name, n, t, o, c, records)};" }
      lines += ["        Ok(Self { #{fs.map { |n, _, _, _| "#{n}: f_#{n}" }.join(', ')} })", "    }", "",
                "    pub fn to_frame(&self) -> Vec<u8> {", "        wire::frame(&Self::FINGERPRINT, &self.encode())", "    }", "",
                "    /// Equal as the wire sees it: floats by their canonical bits (every NaN is one value, -0.0 is not 0.0).",
                "    pub fn wire_eq(&self, other: &Self) -> bool {",
                "        #{fs.map { |n, t, o, _| "(#{eq(t, o, "&self.#{n}", "&other.#{n}")})" }.join(' && ')}", "    }", "",
                "    pub fn from_frame(b: &[u8]) -> Result<Self, wire::Refusal> {",
                "        wire::open(&Self::FINGERPRINT, b, Self::decode)", "    }", "}", ""]
      lines.join("\n")
    end

    def rust_type(tree, optional, boxed = false)
      base = case tree[0]
             when :scalar then SCALARS.fetch(tree[1])
             when :list then "Vec<#{SCALARS.fetch(LISTS.fetch(tree[1]))}>"
             when :record then boxed ? "Box<#{tree[1]}>" : tree[1]
             when :rlist then "Vec<#{tree[1]}>"
             when :map then "std::collections::BTreeMap<String, #{rust_type(tree[1], false)}>"
             end
      optional ? "Option<#{base}>" : base
    end

    # A bool expression: the two `&T` expressions `a` and `b` are equal on the wire. `d` only names closure locals.
    def eq(tree, optional, a, b, d = 0)
      a = "(#{a})"
      b = "(#{b})"
      p = "p#{d}"
      q = "q#{d}"
      if optional
        return "match (#{a}, #{b}) { (Some(#{p}), Some(#{q})) => #{eq(tree, false, p, q, d + 1)}, (None, None) => true, _ => false }"
      end

      both = "#{a}.len() == #{b}.len() && #{a}.iter().zip(#{b}.iter())"
      case tree[0]
      when :scalar then tree[1] == "f64" ? "wire::bits(*#{a}) == wire::bits(*#{b})" : "#{a} == #{b}"
      when :list then tree[1] == "f64_list" ? "#{both}.all(|(#{p}, #{q})| wire::bits(*#{p}) == wire::bits(*#{q}))" : "#{a} == #{b}"
      when :record then "#{a}.wire_eq(#{b})"
      when :rlist then "#{both}.all(|(#{p}, #{q})| #{p}.wire_eq(#{q}))"
      when :map
        "#{both}.all(|((k#{d}, #{p}), (l#{d}, #{q}))| k#{d} == l#{d} && #{eq(tree[1], false, p, q, d + 1)})"
      end
    end

    def encode_field(name, tree, optional)
      return put(tree, "&self.#{name}") unless optional

      "match &self.#{name} { None => o.push(0), Some(v) => { o.push(1); #{put(tree, 'v')} } }"
    end

    # Statements writing one value onto `o: &mut Vec<u8>`; `ref` is an expression of type &T; `d` names the locals.
    def put(tree, ref, d = 0)
      r = ref.start_with?("&") ? "(#{ref})" : ref
      x = "x#{d}"
      case tree[0]
      when :scalar then tree[1] == "string" ? "wire::put_str(o, #{ref});" : "wire::put_#{tree[1]}(o, *#{ref});"
      when :list then "wire::put_u64(o, #{r}.len() as u64); for #{x} in #{r}.iter() { #{put([:scalar, LISTS.fetch(tree[1])], x, d + 1)} }"
      when :record then "#{r}.put_into(o);"
      when :rlist then "wire::put_u64(o, #{r}.len() as u64); for #{x} in #{r}.iter() { #{x}.put_into(o); }"
      when :map
        "wire::put_u64(o, #{r}.len() as u64); for (k#{d}, #{x}) in #{r}.iter() { wire::put_str(o, k#{d}); #{put(tree[1], x, d + 1)} }"
      end
    end

    def decode_field(owner, name, tree, optional, constraints, records)
      path = "wire::join(p, \"#{name}\")"
      c = constraints.key?("max_depth") ? constraints.merge("depth_key" => "#{owner}.#{name}") : constraints
      value = get(tree, c, path, records)
      value = "Box::new(#{value})" if boxed?(owner, tree, records)
      optional ? "if r.tag().map_err(|w| wire::Fault::at(#{path}, w))? { Some(#{value}) } else { None }" : value
    end

    # The smallest number of bytes one value of the type takes (a count is checked against the input left with it).
    def min_bytes(tree, records)
      case tree[0]
      when :scalar then MIN_BYTES.fetch(tree[1])
      when :record then fields(records.fetch(tree[1]), records).sum { |_, t, o, _| o ? 1 : min_bytes(t, records) }
      else 1
      end
    end

    # An expression reading one value (a whole list or map included) off `r`, failing with its path, then checking the
    # constraints `c`. `path` is a Rust expression of the value's String path; `d` only names the Rust locals.
    def get(tree, c, path, records, d = 0)
      s = d.zero? ? "" : d.to_s
      n = "n#{s}"
      i = "i#{s}"
      v = "v#{s}"
      x = "x#{s}"
      k = "k#{s}"
      err = "|w| wire::Fault::at(#{path}, w)"
      at = "format!(\"{}[{}]\", #{path}, #{i})"
      case tree[0]
      when :scalar
        read = "r.#{tree[1]}().map_err(#{err})?"
        checks = scalar_checks(tree[1], c, x, path)
        checks.empty? ? read : "{ let #{x} = #{read}; #{checks.join(' ')} #{x} }"
      when :record then deeper(c, path, "#{tree[1]}::read_in(r, &#{path}, dp)?")
      when :list
        el = LISTS.fetch(tree[1])
        items(n, i, v, c, path, MIN_BYTES.fetch(el), get([:scalar, el], c, at, records, d + 1))
      when :rlist
        items(n, i, v, c, path, min_bytes([:record, tree[1]], records), deeper(c, at, "#{tree[1]}::read_in(r, &#{at}, dp)?"))
      when :map
        m = "m#{s}"
        prev = "prev#{s}"
        kp = "format!(\"{}[{}]\", #{path}, #{k})"
        "{ let #{n} = r.count(#{1 + min_bytes(tree[1], records)}).map_err(#{err})?; " \
        "let mut #{m} = std::collections::BTreeMap::new(); let mut #{prev}: Option<String> = None; " \
        "for _ in 0..#{n} { let #{k} = r.string().map_err(#{err})?; " \
        "if let Some(q) = &#{prev} { if q.as_bytes() >= #{k}.as_bytes() { return Err(wire::Fault::at(#{kp}, " \
        "if *q == #{k} { \"duplicate map key\" } else { \"map keys are not in sorted order\" })); } } " \
        "let #{v} = #{get(tree[1], c, kp, records, d + 1)}; " \
        "#{prev} = Some(#{k}.clone()); #{m}.insert(#{k}, #{v}); } #{m} }"
      end
    end

    # `read`, an expression reading a record, inside the field's max_depth count when it has one.
    def deeper(c, path, read)
      return read unless c.key?("max_depth")

      key = rust_str(c["depth_key"])
      "{ if !dp.enter(#{key}, #{c['max_depth']}) { return Err(wire::Fault::at(#{path}, " \
        "\"nested deeper than max_depth #{c['max_depth']}\")); } let vd = #{read}; dp.leave(#{key}); vd }"
    end

    # A counted list: the count is checked against the input left, then against min_items/max_items, then each item read.
    def items(n, i, v, c, path, min, elem)
      chk = ""
      if c.key?("min_items") || c.key?("max_items")
        chk = "if !wire::items(#{n}, #{opt_usize(c['min_items'])}, #{opt_usize(c['max_items'])}) " \
              "{ return Err(wire::Fault::at(#{path}, \"item count out of range\")); } "
      end
      "{ let #{n} = r.count(#{min}).map_err(|w| wire::Fault::at(#{path}, w))?; #{chk}" \
        "let mut #{v} = Vec::with_capacity(#{n}); for #{i} in 0..#{n} { #{v}.push(#{elem}); } #{v} }"
    end

    # `if` statements refusing a decoded scalar `x` that breaks its constraints.
    def scalar_checks(type, c, x, path)
      refuse = ->(cond, why) { "if !#{cond} { return Err(wire::Fault::at(#{path}, \"#{why}\")); }" }
      out = []
      if type == "string"
        if c.key?("min_length") || c.key?("max_length")
          out << refuse.("wire::chars_between(&#{x}, #{opt_usize(c['min_length'])}, #{opt_usize(c['max_length'])})", "length out of range")
        end
        if c["enum"]
          out << refuse.("wire::one_of(&#{x}, &[#{c['enum'].map { |e| rust_str(e.to_s) }.join(', ')}])", "not one of the allowed values")
        end
      elsif (c.key?("min") || c.key?("max")) && type != "bool"
        out << refuse.("wire::in_range(#{x}, #{opt_lit(c['min'], type)}, #{opt_lit(c['max'], type)})", "value out of range")
      end
      out
    end

    def opt_usize(v)
      return "None" if v.nil?
      raise ArgumentError, "wire: #{v.inspect} is not a non-negative integer" unless v.is_a?(Integer) && v >= 0

      "Some(#{v})"
    end

    def opt_lit(v, type)
      return "None" if v.nil?

      if type == "f64"
        raise ArgumentError, "wire: #{v.inspect} is not a finite number" unless v.is_a?(Numeric) && v.to_f.finite?

        "Some(#{v.to_f}f64)"
      else
        raise ArgumentError, "wire: #{v.inspect} is not an integer (#{type})" unless v.is_a?(Integer)

        "Some(#{v}#{type})"
      end
    end

    def rust_str(s)
      escaped = s.each_char.map do |ch|
        case ch
        when '"' then '\\"'
        when "\\" then "\\\\"
        else ch.ord < 32 ? format("\\u{%x}", ch.ord) : ch
        end
      end
      "\"#{escaped.join}\""
    end
  end
end
