# frozen_string_literal: true

module R2rCore
  # The Rust toolchain every generated crate is built with. A dialect adds `Toolchain::FILE => Toolchain::TEXT` to the
  # files it emits, so rustup picks this version wherever the crate is built.
  module Toolchain
    RUST = "1.100.0"
    FILE = "rust-toolchain.toml"
    TEXT = "[toolchain]\nchannel = \"#{RUST}\"\n"
  end
end
