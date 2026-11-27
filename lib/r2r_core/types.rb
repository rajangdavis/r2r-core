# frozen_string_literal: true

module R2rCore
  # The type tables every dialect (rmcp_dsl, clap_dsl) shares. A dialect aliases them in its schema.rb:
  # `TYPES = R2rCore::Types::TYPES`.
  module Types
    # DSL type -> Rust type.
    TYPES = { i32: "i32", i64: "i64", f64: "f64", bool: "bool", string: "String" }.freeze

    # Types a helper declares for its arguments and result. Lists are spelled out, and a trailing ? means
    # nil-able: string? is "a string or nil".
    HELPER_TYPES = { string: :string, i32: :i32, i64: :i64, f64: :f64, bool: :bool,
                     string_list: :strs, i64_list: :i64s, f64_list: :f64s,
                     string?: :ostr, i32?: :oi32, i64?: :oi64, f64?: :of64, bool?: :obool,
                     string_list?: :ostrs, i64_list?: :oi64s, f64_list?: :of64s }.freeze

    # A snake_case identifier.
    SNAKE  = /\A[a-z][a-z0-9_]*\z/
    # A CamelCase identifier.
    CAMEL  = /\A[A-Z][A-Za-z0-9]*\z/
    # A semantic version, with optional pre-release or build suffix.
    SEMVER = /\A\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?\z/
    # Rust keywords a DSL name may not take.
    RUST_KW = %w[
      as async await break const continue crate dyn else enum extern false fn for if impl in let
      loop match mod move mut pub ref return self Self static struct super trait true type unsafe
      use where while abstract become box do final macro override priv try typeof unsized virtual yield
    ].freeze
  end
end
