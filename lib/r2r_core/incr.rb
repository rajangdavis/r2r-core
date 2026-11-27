# frozen_string_literal: true

module R2rCore
  # Salsa-style incremental computation, plain Ruby: named inputs, derived queries that are memoized, a revision
  # counter, recorded dependencies and early cutoff. See "Persistent incrementality in Rust" (rust-glancer).
  #
  #   db = R2rCore::Incr::Db.new
  #   db.set_input([:text, "a.rb"], "...")                       # bumps the revision only when the value changed
  #   db.query([:words, "a.rb"]) { db.input([:text, "a.rb"]).split.size }
  #
  # A key is any hashable value, by convention [kind, argument]. A query block reads inputs (`input`) and other
  # queries (`query`); each read is recorded as a dependency of the query running. After a revision bump a query is
  # reused when none of its dependencies changed since it was last verified; a dependency that was recomputed to an
  # EQUAL value did not change (early cutoff), so its dependents are not recomputed either. Values are compared
  # with `==`. A query block must be a pure function of what it reads through the Db.
  module Incr
    class Cycle < StandardError; end

    Entry = Struct.new(:value, :changed_at, :verified_at, :deps, :block, keyword_init: true)

    class Db
      attr_reader :revision

      # computed / reused / cutoff counts per query kind (the first element of the key), for tests and timing.
      attr_reader :stats

      def initialize
        @revision = 0
        @inputs = {}  # key => Entry (value, changed_at)
        @queries = {} # key => Entry
        @running = [] # frames: { key:, deps: [] }
        @stats = Hash.new { |h, k| h[k] = { computed: 0, reused: 0, cutoff: 0 } }
      end

      def set_input(key, value)
        old = @inputs[key]
        return value if old && old.value == value

        @revision += 1
        @inputs[key] = Entry.new(value: value, changed_at: @revision)
        value
      end

      # The value of an input (nil when never set), recorded as a dependency of the running query.
      def input(key)
        record(key)
        (@inputs[key] ||= Entry.new(value: nil, changed_at: 0)).value
      end

      # The value of a derived query: memoized, reverified after a revision bump, recomputed only when a
      # dependency really changed. The block is kept so a later verification can recompute without the caller.
      def query(key, &block)
        record(key)
        entry = (@queries[key] ||= Entry.new(verified_at: -1, deps: []))
        entry.block = block if block
        refresh(key, entry)
        entry.value
      end

      private

      def record(key)
        deps = @running.last&.fetch(:deps)
        deps << key if deps && !deps.include?(key)
      end

      def changed_at(key)
        if @queries.key?(key)
          refresh(key, @queries[key])
          @queries[key].changed_at
        else
          (@inputs[key] ||= Entry.new(value: nil, changed_at: 0)).changed_at
        end
      end

      def refresh(key, entry)
        raise Cycle, "query #{key.inspect} depends on itself" if @running.any? { |f| f[:key] == key }

        kind = key.is_a?(Array) ? key.first : key
        if entry.verified_at == @revision ||
           (entry.verified_at >= 0 && entry.deps.none? { |dep| changed_at(dep) > entry.verified_at })
          entry.verified_at = @revision
          @stats[kind][:reused] += 1
          return
        end
        recompute(key, entry, kind)
      end

      def recompute(key, entry, kind)
        frame = { key: key, deps: [] }
        @running.push(frame)
        begin
          value = entry.block.call
        ensure
          @running.pop
        end
        @stats[kind][:computed] += 1
        if entry.verified_at >= 0 && entry.value == value
          @stats[kind][:cutoff] += 1 # an equal result: dependents see no change
        else
          entry.value = value
          entry.changed_at = @revision
        end
        entry.deps = frame[:deps]
        entry.verified_at = @revision
      end
    end
  end
end
