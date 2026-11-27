# frozen_string_literal: true

require "digest"

module R2rCore
  # The one place a reader lowers a body. A reader hands a FRAME to `lower` and gets the body's IR back at once; a reader
  # that queues its bodies (Queue, below) lowers them in the order that allocates regex ids (RE_n) and flags as before.
  #
  #   frame = { slot: :tool, mode: :body, blk: Prism::BlockNode, label: "tool `add`", input: params_struct,
  #             output: "Sum" | nil, sig: { names:, types:, ret:, kw: } (mode :helper), helpers: table,
  #             structs: [...], outputs: [...], opts: { mime_type: ... } }
  #   ctx   = { surface:, path:, regexes:, externs:, flags:, bindings: }   # what the reader owns
  #           or { build: ->(frame) { body } } when the reader has its own Body class (axum_dsl): `build` replaces the rest
  #
  # mode :body lowers a block returning the declared result, :helper a block with a typed signature, :def a binding
  # method written in Ruby (`blk` is then the binding fn, not a block).
  module Verbs
    SLOTS = %i[tool prompt message resource complete helper binding command law route].freeze
    MODES = %i[body helper def].freeze
    CTX_KEYS = %i[surface path regexes externs flags bindings].freeze

    # Two-pass lowering. A reader reads every declaration first and queues what needs a lowered body or a
    # lowering-order id (RE_n); `flush` then runs the queue in the order one-pass reading used (helpers, tools, prompts,
    # resources; field patterns before any body), so the IR is the same as it was. What moved is the order of
    # REFUSALS: a mistake in a declaration (duplicate name, bad params, bad uri) is now reported before a mistake in the
    # body of an earlier verb. That is intended; it is what lets a body be lowered, or reused, apart from its declaration.
    class Queue
      def initialize
        @steps = []
      end

      attr_reader :steps

      # Queue `blk` for `flush`.
      def step(&blk)
        @steps << blk
        nil
      end

      # A placeholder Hash that `flush` fills in place with the value of `blk` (a lowered body).
      def defer(&blk)
        slot = {}
        @steps << -> { slot.replace(blk.call) }
        slot
      end

      def flush
        @steps.shift.call until @steps.empty?
      end
    end

    # Incremental lowering: with an R2rCore::Incr::Db set, each body's lowering is a query keyed by everything it reads
    # (its source and position, its frame, the externs, the loaded bindings, the declared features, whether types are
    # collected, and how many regexes exist so far: RE_n ids depend on it). What a lowering does to its context (new
    # regexes, flags, notices, collected types) is part of the query's value and is replayed when the value is reused.
    # A body that reads something else must add it to `stamp`. A reader whose surface is rebuilt per body never hits.
    @incr = nil
    class << self
      attr_accessor :incr

      def with_incr(db)
        old = @incr
        @incr = db
        yield
      ensure
        @incr = old
      end
    end

    def self.copy(x) = Marshal.load(Marshal.dump(x))

    def self.flag_delta(before, after)
      after.each_with_object({}) do |(k, v), out|
        if !before.key?(k) then out[k] = copy(v)
        elsif v.is_a?(Hash) && before[k].is_a?(Hash) then (d = flag_delta(before[k], v)).empty? || out[k] = d
        elsif before[k] != v then out[k] = copy(v)
        end
      end
    end

    def self.flag_merge(into, delta)
      delta.each { |k, v| into[k].is_a?(Hash) && v.is_a?(Hash) ? flag_merge(into[k], v) : into[k] = copy(v) }
    end

    def self.stamp(ctx, frame)
      loc = frame[:blk].location
      sig = frame[:sig]&.merge(kw: frame[:sig][:kw]&.map { |n, t, _| [n, t] })
      bindings = ctx[:bindings].transform_values { |f| f.respond_to?(:source) ? f.source : f.class.name }
      Digest::SHA256.hexdigest(Marshal.dump([frame[:blk].slice, loc.start_line, loc.start_column, frame.except(:blk, :sig), sig,
                                             ctx[:externs], bindings, ctx[:flags]["features"], !ctx[:flags]["types"].nil?,
                                             ctx[:regexes].size, ctx[:surface].object_id]))
    end

    def self.lower_cached(db, ctx, frame)
      key = [ctx[:path], frame[:slot], frame[:label]]
      db.set_input([:stamp, *key], stamp(ctx, frame))
      notes = ctx[:surface].host::Notify if ctx[:surface].host.const_defined?(:Notify)
      types = ctx[:flags]["types"]
      ran = false
      value = db.query([:lower, *key]) do
        db.input([:stamp, *key])
        ran = true
        before = copy(ctx[:flags].except("types"))
        regexes, noted, typed = ctx[:regexes].size, notes&.notes&.size, types&.mark
        ir = lower_once(ctx, frame)
        { ir: copy(ir), regexes: copy(ctx[:regexes][regexes..]), flags: flag_delta(before, ctx[:flags].except("types")),
          notes: notes ? copy(notes.notes[noted..]) : [], types: types ? types.since(typed) : [] }
      end
      unless ran
        ctx[:regexes].concat(copy(value[:regexes]))
        flag_merge(ctx[:flags], value[:flags])
        notes.notes.concat(copy(value[:notes])) if notes
        types&.replay(value[:types])
      end
      copy(value[:ir])
    end

    def self.lower(ctx, frame)
      slot, mode = frame[:slot], frame[:mode]
      raise ArgumentError, "unknown body slot #{slot.inspect} (have: #{SLOTS.join(', ')})" unless SLOTS.include?(slot)
      raise ArgumentError, "unknown body mode #{mode.inspect} (have: #{MODES.join(', ')})" unless MODES.include?(mode)

      missing = (ctx[:build] ? [] : CTX_KEYS) - ctx.keys
      raise ArgumentError, "body context lacks #{missing.join(', ')}" unless missing.empty?
      raise ArgumentError, "#{slot} body needs a block, got #{frame[:blk].class}" if mode != :def && !frame[:blk].is_a?(Prism::BlockNode)
      raise ArgumentError, "#{slot} helper body needs a sig (names, types, ret)" if mode == :helper && !(frame[:sig] && frame[:sig].values_at(:names, :types, :ret).none?(&:nil?))

      return lower_cached(incr, ctx, frame) if incr && !ctx[:build] && mode != :def

      lower_once(ctx, frame)
    end

    def self.lower_once(ctx, frame)
      mode = frame[:mode]
      body = ctx[:build] ? ctx[:build].call(frame) : Body.new(ctx[:surface], ctx[:path], frame.fetch(:input), ctx[:regexes], ctx[:externs], ctx[:flags], frame[:label],
                      ctx[:bindings], frame.fetch(:helpers, {}), frame.fetch(:structs, []), frame.fetch(:outputs, []),
                      **frame.fetch(:opts, {}))
      case mode
      when :body then body.lower(frame[:blk], frame[:output])
      when :helper then body.lower_helper(frame[:blk], frame[:sig][:names], frame[:sig][:types], frame[:sig][:ret], frame[:sig][:kw])
      else body.lower_def(frame[:blk])
      end
    end
  end

  # One declared verb as a value: the slot it fills, the pure header of its declaration (nil for a sub-body with no
  # declaration of its own, such as a prompt's `complete` block or a binding function) and the frame `Verbs.lower` takes.
  # A reader records these in the order it reads them; `lower` is the call it used to make directly.
  Verb = Data.define(:slot, :header, :frame) do
    def initialize(slot:, header:, frame:)
      raise ArgumentError, "unknown verb slot #{slot.inspect} (have: #{Verbs::SLOTS.join(', ')})" unless Verbs::SLOTS.include?(slot)
      raise ArgumentError, "verb slot #{slot.inspect} differs from its frame's slot #{frame[:slot].inspect}" unless frame[:slot] == slot

      super
    end

    def lower(ctx) = Verbs.lower(ctx, frame)
  end
end

