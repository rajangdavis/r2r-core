# frozen_string_literal: true

module R2rCore
  module Lsp
    # The Rust client of language servers (client/, a crate): it starts a server, tells it the text of files, keeps
    # every file's diagnostics and hands an app those of the file in front, with hover, tokens and completion. A
    # dialect whose app speaks to a language server writes `files` into the workspace it generates, under a folder of
    # its choosing, as a member crate named CRATE. Loaded on its own (`require "r2r_core/lsp/client"`) it needs
    # nothing else of r2r-core.
    module Client
      DIR = File.join(__dir__, "client").freeze
      # The package's name, and the name Rust code says (`use r2r_lsp_client as lsp;`).
      CRATE = "r2r-lsp-client"
      LIB = "r2r_lsp_client"

      # { path in the crate's folder => text }
      def self.files
        %w[Cargo.toml src/lib.rs].to_h { |rel| [rel, File.read(File.join(DIR, rel), encoding: "UTF-8")] }
      end
    end
  end
end
