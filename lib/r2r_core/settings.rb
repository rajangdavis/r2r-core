# frozen_string_literal: true

module R2rCore
  # The setting resolver (flag, then environment variable, then default) as Rust text, for a generated crate to paste in as
  # the module `settings`. Nothing is resolved in Ruby: see settings/runtime.rs for the rules.
  module Settings
    module_function

    def runtime = File.read(File.join(__dir__, "settings", "runtime.rs"), encoding: "UTF-8")
  end
end
