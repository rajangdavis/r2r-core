# frozen_string_literal: true

module R2rCore
  class Body
    # `begin ... rescue Kind => e ... end` and the typed `raise` forms (`raise`, `raise Kind`), one copy for every dialect.
    # The region is a labelled Rust block, not a closure, so a `return`, a guard, a halt and a redirect in it leave the
    # body untouched; the `?` of every call that can fail inside it becomes a `break 'label Err(..)` (try_op), the
    # clauses match that error, and a kind no clause takes leaves by the same road the region itself would have, which
    # is the enclosing region or the body.
    #
    #   { let __r = 'rescue1: { LETS Ok::<_, ERROR_TYPE>(VALUE) };
    #     match __r { Ok(__v) => __v,
    #                 Err(__err1 @ (PATTERN)) => { CLAUSE },
    #                 Err(__err1) => return Err(__err1) } }
    #
    # A dialect that names its error kinds supplies, on its Body class (read with `self.class::X`, like RAISE_KINDS):
    #   CLASSES    the class a clause names => the kind (StandardError => :standard_error is the group)
    #   GROUP      the kinds StandardError takes
    #   PATTERNS   kind => the Rust pattern that matches it
    #   ERROR_TYPE the Rust error type of a region (a bare `?` converts into it with `from`)
    # and, as methods, kind_error(kind, msg) (the Rust value `raise Kind` builds), rescued_class_name_code(var) (what
    # `e.class.name` is) and rescue_closure_message (a reason `rescue` is refused where the body is a closure of its own
    # error road, nil elsewhere). A dialect that names no kinds (the defaults below) refuses all of it with a pointer.
    module Rescue
      CLASSES = {}.freeze
      GROUP = [].freeze
      PATTERNS = {}.freeze
      ERROR_TYPE = nil

      private

      def rescue_labels = (@rescue_labels ||= [])
      def rescue_clauses = (@rescue_clauses ||= [])
      def rescue_vars = (@rescue_vars ||= {})
      def rescued_ir = (@rescued || []).map { |r| r.transform_keys(&:to_s) }

      # A reason `begin ... rescue` cannot be written here (a closure with its own error road), or nil.
      def rescue_closure_message = nil

      # The Rust value `raise Kind` builds for `kind`, with `msg` the Rust String expression of the message.
      def kind_error(kind, _msg) = raise(NotImplementedError, "#{self.class} names error kinds but defines no kind_error(#{kind.inspect}, msg)")

      # Whether `raise Kind, "message"` is refused for `kind` (its error carries no message).
      def kind_takes_no_message?(_kind) = false

      # A class name for the refusals to show as an example, for a `:rescue` or a `:raise` clause.
      def class_example(_use) = self.class::CLASSES.keys.first

      # What `e.class.name` is in Rust, `var` being the clause's error variable.
      def rescued_class_name_code(_var) = raise(NotImplementedError, "#{self.class} names error kinds but defines no rescued_class_name_code")

      # The region a failure here leaves, if there is one. Where the body is a closure of its own (see
      # rescue_closure_message) a failure leaves with a plain `?`.
      def rescue_label = (rescue_closure_message ? nil : rescue_labels.last)

      # The `?` of a call that can fail: leaves the body, or the enclosing `rescue` region.
      def try_op(code)
        label = rescue_label
        return "#{code}?" unless label

        "match #{code} { Ok(__v) => __v, Err(__x) => break '#{label} Err(#{self.class::ERROR_TYPE}::from(__x)) }"
      end

      # `return Err(error)`, or `break 'label Err(error)` inside a region.
      def escape_err(error)
        label = rescue_label
        label ? "break '#{label} Err(#{error})" : "return Err(#{error})"
      end

      # `raise` with no arguments, or `raise Kind ...`: nil for any other raise.
      def raise_form(node, args, env)
        return raise_again(node) if args.empty?
        return raise_kind(node, args, env) if args[0].is_a?(Prism::ConstantPathNode) || args[0].is_a?(Prism::ConstantReadNode)

        nil
      end

      def rescue_stmt(n, env)
        e, = rescue_expr(n, env)
        ["let _ = #{unparen(e)};"]
      end

      def rescue_expr(n, env)
        bad(n, "`begin ... rescue` is not available in this DSL: its bodies fail with a plain message and name no error kinds a clause could take; check the value first (`if`) and answer the fallback in the `else`") if self.class::CLASSES.empty?
        closure = rescue_closure_message
        bad(n, closure) if closure
        bad(n.else_clause, "`else` in a `begin ... rescue` is deferred; put the code that follows the begin block after `end`") if n.else_clause
        bad(n.ensure_clause, "`ensure` is deferred; write the cleanup after the `begin ... end`, on the path that matters") if n.ensure_clause
        bad(n, "a `begin` without a `rescue` clause does nothing; add `rescue Kind` or remove the `begin`") unless n.rescue_clause
        bad(n, "an empty `begin` block; give it a value") unless n.statements

        clauses = rescue_clause_list(n.rescue_clause)
        seq = (@rescue_seq = (@rescue_seq || 0) + 1)
        label = "rescue#{seq}"
        err = "__err#{seq}"
        outer = @raises
        @raises = {}
        rescue_labels.push(label)
        begin
          lets, value, type = branch(n.statements, env.dup, n)
        ensure
          rescue_labels.pop
        end
        raised = @raises
        @raises = outer
        bad(n.statements, "a `begin` block must end in a value, not in `return` or `raise`: the clauses give the value when it fails") if type == :never
        check_rescue_clauses(clauses, raised)

        parts = clauses.map { |c| lower_rescue_clause(c, env, err) }
        result = parts.reduce(type) { |t, (_, _, ct)| unify(n, t, ct) }
        propagate_unrescued(raised, clauses)
        value = coerce(value, type, result) || value
        arms = clauses.zip(parts).map do |c, (clets, cexpr, ctype)|
          patterns = c[:kinds].map { |k| self.class::PATTERNS.fetch(k) }
          pattern = patterns.one? ? patterns.first : "(#{patterns.join(' | ')})"
          "Err(#{err} @ #{pattern}) => #{branch_block(clets, coerce(cexpr, ctype, result) || cexpr)},"
        end
        region = "'#{label}: { #{(lets + ["Ok::<_, #{self.class::ERROR_TYPE}>(#{value})"]).join(' ')} }"
        ["{ let __r = #{region}; match __r { Ok(__v) => __v, #{arms.join(' ')} Err(#{err}) => #{escape_err(err)}, } }", result, false]
      end

      # [{ node:, names:, kinds:, var: }, ...] for the chain of rescue clauses, refusing the spellings that are deferred.
      def rescue_clause_list(first)
        classes = self.class::CLASSES
        list = []
        node = first
        while node
          names = node.exceptions.map { |ex| rescue_class_name(ex) }
          names = ["StandardError"] if names.empty?
          kinds = names.flat_map { |nm| classes.fetch(nm) == :standard_error ? self.class::GROUP : [classes.fetch(nm)] }.uniq
          ref = node.reference
          if ref && !ref.is_a?(Prism::LocalVariableTargetNode)
            bad(ref, "`rescue ... => name` takes a plain local name; `e.message` and `e.class.name` are all the error has")
          end
          bad(node, "an empty `rescue` clause; give it a value") unless node.statements
          list << { node: node, names: names, kinds: kinds, var: ref }
          node = node.subsequent
        end
        list
      end

      def rescue_class_name(ex)
        classes = self.class::CLASSES
        name = case ex
               when Prism::ConstantReadNode then ex.name.to_s
               when Prism::ConstantPathNode then ex.full_name
               else bad(ex, "`rescue` takes class names such as #{class_example(:rescue)}, or
 none for StandardError")
               end
        bad(ex, "panics are not rescued; write `rescue => e` to take every failure a body can raise") if name == "Exception"
        bad(ex, "`#{name}` is not an error a body can rescue", word: name, from: classes.keys) unless classes.key?(name)
        name
      end

      # What each clause really takes of what the region can raise, and the refusals that need that: a kind nothing
      # in the region can raise, and a clause an earlier one already covers.
      def check_rescue_clauses(clauses, raised)
        taken = []
        clauses.each do |c|
          c[:names].each do |nm|
            kind = self.class::CLASSES.fetch(nm)
            ok = kind == :standard_error ? raised.keys.intersect?(self.class::GROUP) : raised.key?(kind)
            bad(c[:node], "nothing in this `begin` block can raise #{nm}; #{rescue_can_raise(raised)}") unless ok
          end
          bad(c[:node], "this `rescue` is never reached: an earlier clause already takes #{c[:names].join(', ')}") if (c[:kinds] - taken).empty?
          c[:caught] = (c[:kinds] & raised.keys) - taken
          c[:raised] = raised
          taken |= c[:kinds]
        end
      end

      def rescue_can_raise(raised)
        return "it cannot fail" if raised.empty?

        list = raised.map do |kind, sources|
          name = self.class::RAISE_KINDS.fetch(kind)
          note = self.class::GROUP.include?(kind) ? "" : " (which no `rescue` takes)"
          "#{name}#{note} through #{sources.first(3).join(', ')}"
        end
        "it can raise #{list.join('; ')}"
      end

      def lower_rescue_clause(c, env, err)
        cenv = env.dup
        var = c[:var]
        if var
          cenv[var.name] = :rescued_error
          rescue_vars[var.name] = err
          @declared << [var.name, var, "rescue variable"]
        end
        rescue_clauses.push({ err: err, caught: c[:caught], line: c[:node].location.start_line })
        begin
          lets, value, type = branch(c[:node].statements, cenv, c[:node])
        ensure
          rescue_clauses.pop
          rescue_vars.delete(var.name) if var
        end
        line = c[:node].location.start_line
        @rescued ||= []
        c[:caught].each { |kind| @rescued << { kind: self.class::RAISE_KINDS.fetch(kind), line: line, sources: c[:raised][kind] } }
        [lets, value, type]
      end

      # The kinds no clause takes go on to whatever encloses this region, with the calls that raise them.
      def propagate_unrescued(raised, clauses)
        taken = clauses.flat_map { |c| c[:caught] }
        raised.each do |kind, sources|
          ((@raises[kind] ||= []).concat(sources)).uniq! unless taken.include?(kind)
        end
      end

      # `e.message` and `e.class.name`, the two things a rescued error has; nil for any other call.
      def rescued_error_call(n, env)
        recv = n.receiver
        if n.name == :name && n.arguments.nil? && recv.is_a?(Prism::CallNode) && recv.name == :class && rescued_error?(recv.receiver, env)
          @read[recv.receiver.name] = true
          return [rescued_class_name_code(rescue_vars.fetch(recv.receiver.name)), :string, false]
        end
        return nil unless rescued_error?(recv, env)

        @read[recv.name] = true
        return ["#{rescue_vars.fetch(recv.name)}.to_string()", :string, false] if n.name == :message && n.arguments.nil?

        bad(n, "the rescued error `#{recv.name}` has `message` and `class.name`, nothing else")
      end

      def rescued_error?(node, env) = node.is_a?(Prism::LocalVariableReadNode) && env[node.name] == :rescued_error

      # Bare `raise`: the error the enclosing clause caught, raised again.
      def raise_again(node)
        bad(node, "a bare `raise` re-raises a rescued error and this DSL has no `begin ... rescue`; write `raise \"message\"` to fail with a message") if self.class::CLASSES.empty?
        clause = rescue_clauses.last or
          bad(node, "a bare `raise` re-raises the error a `rescue` clause caught, so it is written inside one; write `raise \"message\"` to fail with a message")
        clause[:caught].each { |kind| raises!(kind, "raise (line #{node.location.start_line})") }
        [escape_err(clause[:err]), :never, false]
      end

      # `raise ActiveRecord::RecordNotFound`, `raise KeyError, "message"`: a failure of a kind the dialect defines.
      def raise_kind(node, args, env)
        classes = self.class::CLASSES
        bad(args[0], "`raise Kind` is not available in this DSL: its bodies fail with a plain message; write `raise \"message\"`") if classes.empty?
        name = args[0].is_a?(Prism::ConstantPathNode) ? args[0].full_name : args[0].name.to_s
        kind = classes[name]
        bad(args[0], "`raise` takes a framework error class such as #{class_example(:raise)}, or
 a message string", word: name, from: classes.keys) if kind.nil?
        bad(args[0], "`raise StandardError` names a group; raise one kind, or `raise \"message\"` for a RuntimeError") if kind == :standard_error
        bad(node, "`raise #{name}` takes no message") if args.size > 1 && kind_takes_no_message?(kind)

        bad(node, "`raise #{name}, \"message\"` takes one message") if args.size > 2
        msg = "#{rstr(name)}.to_string()"
        if args[1]
          m = expr(args[1], env)
          bad(args[1], "`raise` needs a string message, got #{m[1]}") unless %i[str string].include?(m[1])
          msg = m[1] == :str ? "#{m[0]}.to_string()" : m[0]
        end
        raises!(kind, "raise #{name} (line #{node.location.start_line})")
        [escape_err(kind_error(kind, msg)), :never, false]
      end
    end

    include Rescue
  end
end
