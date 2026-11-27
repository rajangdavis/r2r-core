# frozen_string_literal: true

module R2rCore
  # One extra call handler of a surface. `fn` is called as fn.call(body, call_node, env) and returns
  # [rust, type, atomic]; `origin` is where the dialect registered it (the proc's own file:line). A value handler
  # (BodySurface#values) is also given the receiver's [rust, type, atomic].
  BodyHandler = Data.define(:fn, :origin) do
    def call(body, node, env, *rest) = fn.call(body, node, env, *rest)
  end

  # What a dialect hands the shared Body (R2rCore::Body.new(surface, ...)): a frozen plain value, built once per
  # dialect (or per body, when it depends on the program) and passed in. The Body never subclasses and is never
  # evaluated into a dialect; everything that is the dialect's arrives here.
  #
  #   host       the dialect module. The Body takes from it Diag (`bad`, `nodename`), TypeNames, JsonLiteral, Notify,
  #              SNAKE, RUST_KW and the Rust literal writers rstr / esc / rchar: its errors, its notices and its
  #              name rules stay the dialect's own.
  #   context    request-context built-ins a body may read as a bare name: { name => [rust, type] }. Using one makes
  #              the generated tool fn take the request context. Empty for a dialect with no request.
  #   refused    built-ins the shared body knows but this dialect does not offer: { name => refusal text }. A bare
  #              call of one of these names is refused with the text, in a statement or in a value.
  #   receivers  extra calls on a bare name: { "srv" => BodyHandler }. `srv.anything(...)` is handed to the Handler,
  #              which lowers the call through the Body's handler API (expr, coerce, flags, fields, mark_fallible!).
  #   calls      bare-name value built-ins (`elicit(...)`, `setting(:x)`): { name => BodyHandler }. A call with no receiver
  #              whose name is here is handed to the handler, which returns [rust, type, atomic] like a receiver handler.
  #   statements bare-name statement built-ins (`progress(...)`, `log(...)`): { name => BodyHandler } returning the
  #              emitted lines. A statement name used as a value is refused, and the list of what may stand as a
  #              statement is derived from these names.
  #   values     methods on a value a call returns, by the type tag it returns it under: { tag => BodyHandler }, called as
  #              fn.call(body, call_node, env, receiver) with the receiver's [rust, type, atomic]. It returns the lowered
  #              [rust, type, atomic], or nil to leave the call to the body's ordinary method errors.
  #   lists      value tags that are lists the `each` statement may loop over: { tag => element type }.
  #   structs    the synthetic structs the values carry, so the body's struct-field reader reads their fields.
  #   ivars      nil (the default): `@x = ...` in a body is refused with a pointer to a local. A BodyHandler: instance
  #              variables are allowed, and it is called as fn.call(body, assignment_node, env) before each one is lowered,
  #              so the dialect can add its own checks (refusing with body.bad); its return value is ignored.
  #   origin     the dialect file:line that built this surface, for diagnostics.
  #
  # Derived, not declared: #allowed_methods (the refusal message, the generated skill) is the base language plus the
  # context names, so it cannot drift from what the body accepts.
  BodySurface = Data.define(:host, :context, :refused, :receivers, :calls, :statements, :values, :lists, :structs, :ivars, :origin) do
    def self.handler(&fn) = BodyHandler.new(fn: fn, origin: fn.source_location.join(":"))

    def self.build(host:, context: {}, refused: {}, receivers: {}, calls: {}, statements: {}, values: {}, lists: {}, structs: [], ivars: nil)
      receivers = receivers.to_h { |name, h| [name.to_s, as_handler(h)] }
      new(host: host, context: context.dup.freeze, refused: refused.dup.freeze, receivers: receivers.freeze,
          calls: calls.to_h { |name, h| [name.to_sym, as_handler(h)] }.freeze,
          statements: statements.to_h { |name, h| [name.to_sym, as_handler(h)] }.freeze,
          values: values.to_h { |tag, h| [tag.to_sym, as_handler(h)] }.freeze, lists: lists.dup.freeze, structs: structs.dup.freeze,
          ivars: ivars && as_handler(ivars),
          origin: caller_locations(1, 1).first.to_s)
    end

    def self.as_handler(h) = h.is_a?(BodyHandler) ? h : BodyHandler.new(fn: h, origin: h.source_location.join(":"))

    # Every method name a body may call, as strings: the shared language plus this dialect's context built-ins.
    def allowed_methods = (Body::BASE_METHODS + context.keys.map(&:to_s)).freeze

    # Every bare name this surface gives a meaning to, as symbols: the context built-ins, the calls and the
    # statements. A dialect derives its reserved names, completions and docs from this, so they cannot drift.
    def builtin_names = (context.keys + calls.keys + statements.keys).freeze
  end
end
