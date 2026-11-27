# frozen_string_literal: true

module R2rCore
  # What a dialect file exposes to, or takes from, another part of a composition, derived from the dialect's own
  # schema table (its signature table) and the IR its reader produced. The kernel names no dialect: a schema entry
  # is marked as data,
  #
  #   exposes: :operation   the keyword's declarations are operations other parts can call
  #   takes:   :operation   the keyword's declarations can be given an operation each
  #   ir:      { list: "tools", about: "description", input: "params", structs: "params", output: "output",
  #              read_only: %w[annotations read_only], line: "line" }   where the declarations sit in the IR;
  #              an optional `port: "port"` names the IR key holding the port the file listens on
  #   over:    { mcp: { need: { "transport" => "http" }, hint: "..." } } how an exposing part can be reached, and
  #                                                what its IR must hold for that
  #   types:   [:i32, ...]                 the input field types a taking keyword accepts
  #
  # and everything below is a module function over plain hashes.
  module Exposed
    class Error < Dialects::Error; end

    REQUIRED = %i[name about input effect source].freeze
    # The types an operation's input field may have between parts, each with its Rust type. A dialect that takes
    # operations names the ones it accepts (`types:`); the writer of a client spells each from here.
    FIELD_TYPES = %w[string i32 i64 f64 bool string_list i64_list f64_list].to_h do |t|
      [t, Types::TYPES[t.to_sym] || CompositeTypes::VALUES.fetch(t)[1]]
    end.freeze
    NOT_FIELD_KEYS = %w[name type optional line kind].freeze

    module_function

    # [keyword, entry] of the first schema entry carrying `key: :operation` (key is :exposes or :takes), or nil.
    def marker(schema, key) = schema.find { |_, entry| entry[key] == :operation }

    # The operations the file exposes, as { name:, about:, input: [{ name:, type:, optional:, ... }], output:,
    # effect: :read | :write, source: "file.rb:LINE" }; output nil means text.
    def derive(schema, ir, path)
      _, entry = marker(schema, :exposes)
      return [] unless entry

      at = entry.fetch(:ir)
      structs = ir.fetch(at[:structs]).to_h { |s| [s["name"], s] }
      ir.fetch(at[:list]).map do |decl|
        fields = structs.fetch(decl[at[:input]], { "fields" => [] })["fields"]
        { name: decl["name"], about: decl[at[:about]], input: fields.map { |f| field(f) }, output: decl[at[:output]],
          effect: decl.dig(*at[:read_only]) ? :read : :write, source: "#{File.basename(path)}:#{decl[at[:line]]}" }
      end
    end

    # Raises Error, naming the source, for an operation lacking a required key or reusing a name.
    def check(ops)
      seen = {}
      ops.each do |op|
        missing = REQUIRED.select { |k| op[k].nil? }
        raise Error, "#{op[:source] || '?'}: operation `#{op[:name]}` lacks #{missing.join(', ')}" unless missing.empty?
        if (have = seen[op[:name]])
          raise Error, "#{op[:source]}: operation `#{op[:name]}` is already exposed at #{have}"
        end

        seen[op[:name]] = op[:source]
      end
      ops
    end

    # The transports (`over:` words) an exposing dialect can be reached by.
    def ways(schema)
      _, entry = marker(schema, :exposes)
      entry ? (entry[:over] || {}).keys : []
    end

    # nil when the exposing file's IR meets what `way` needs, else the hint saying what to change.
    def unmet(schema, ir, way)
      _, entry = marker(schema, :exposes)
      rule = entry[:over].fetch(way)
      rule[:need].all? { |k, v| ir[k] == v } ? nil : rule[:hint]
    end

    # Whether the exposing dialect says where its files listen (a `port:` key in the marked entry's `ir:` map).
    def listens?(schema)
      _, entry = marker(schema, :exposes)
      entry ? entry.fetch(:ir).key?(:port) : false
    end

    # The port the exposing file listens on; nil when it serves on standard input and output instead.
    def port(schema, ir)
      _, entry = marker(schema, :exposes)
      ir[entry.fetch(:ir).fetch(:port)]
    end

    # The declarations a taking file already has, as [{ name:, source: }], to find clashes with exposed names.
    # A taking dialect that puts connected operations in a separate client module omits `ir:` and has no clashes.
    def declarations(schema, ir, path)
      _, entry = marker(schema, :takes)
      return [] unless entry && entry[:ir]

      at = entry.fetch(:ir)
      ir.fetch(at[:list]).map { |d| { name: d["name"], source: "#{File.basename(path)}:#{d[at[:line]]}" } }
    end

    # The input field types the taking dialect accepts, as strings.
    def takes_types(schema)
      _, entry = marker(schema, :takes)
      entry[:types].map(&:to_s)
    end

    # [op, field] of the first input field whose type the taking dialect cannot accept, or nil.
    def untaken(schema, ops)
      types = takes_types(schema)
      ops.each do |op|
        bad = op[:input].find { |f| !types.include?(f[:type].to_s) }
        return [op, bad] if bad
      end
      nil
    end

    def field(f)
      { name: f["name"], type: f["type"], optional: f["optional"] ? true : false }
        .merge(f.reject { |k, _| NOT_FIELD_KEYS.include?(k) }.transform_keys(&:to_sym))
    end
  end
end
