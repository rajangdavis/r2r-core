# frozen_string_literal: true

module R2rCore
  # A shape is a type the kernel owns: a composition declares it (`shape NAME do field F, TYPE end`, or in a types
  # file) and says which operations take it (`operation OP, takes: SHAPE`). Dialect files never name a shape; they
  # keep their own fields, and the kernel compares the two when the composition is read. Plain data and module
  # functions: a shape is { name:, fields: [{ name:, type:, optional: }], path:, line: } (Compose reads it).
  module Shapes
    module_function

    # What keeps `input` (an operation's fields, as Exposed.derive gives them) from satisfying the shape, as phrases;
    # empty when it does. Satisfying is the same field names with the same types and the same optional marks, in any
    # order.
    def differences(shape, input)
      have = input.to_h { |f| [f[:name], f] }
      want = shape[:fields].to_h { |f| [f[:name], f] }
      missing = (want.keys - have.keys).map { |n| "it has no field `#{n}` (the shape has `#{n}`, #{say(want[n])})" }
      changed = (want.keys & have.keys).reject { |n| say(have[n]) == say(want[n]) }
                                       .map { |n| "field `#{n}` is #{say(have[n])} (the shape says #{say(want[n])})" }
      extra = (have.keys - want.keys).map { |n| "field `#{n}` (#{say(have[n])}) is not in the shape" }
      missing + changed + extra
    end

    def say(field) = "#{"optional " if field[:optional]}`#{field[:type]}`"
  end
end
