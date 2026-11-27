# frozen_string_literal: true

require "prism"

module R2rCore
  # The kernel's table of dialects, keyed by the root keyword a dialect's files start with (`server`, `cli`).
  # The kernel names no dialect: each dialect ships lib/r2r_dialect/<name>.rb, which requires the dialect and
  # calls `register`; `load_all` requires every such file on the load path or in an installed gem.
  module Dialects
    class Error < StandardError; end

    # `domain` is what a composition calls the dialect (`part ..., dsl: :mcp`): the kind of program it writes, not the
    # Rust package it writes it with. It is the root keyword unless the dialect registers another name.
    Dialect = Struct.new(:root, :name, :build, :entry, :part, :schema, :read, :client, :domain)

    # The Rust function a dialect's part exposes for the kernel-written `main` to call: `fn` is its name, `async`
    # says whether `main` must `.await` it, `attribute` is the runtime attribute `main` then needs (nil if none).
    # The function returns `std::process::ExitCode`. `serves` marks a long-running server (as opposed to a command
    # that runs and exits): a composition's `serve` may only name a part whose entry serves. `from` (optional) names the
    # same entry taking its argument list, `fn(Vec<std::ffi::OsString>)` with the program name first: a composed binary
    # runs a command part that is not its `entry` as `PROGRAM PART ...` through it. `main_thread` marks an entry that
    # must run on the process's main thread (a window toolkit): the kernel's `main` calls it there, and when the binary
    # also serves, it first starts the served parts on a background thread.
    Entry = Struct.new(:fn, :async, :attribute, :serves, :from, :main_thread, keyword_init: true)


    # A dialect file placed as one part of a larger crate (see Compose): `source` is its Rust as a module
    # (everything its own src/main.rs holds except `main`), `files` the extra Rust files it needs, by path relative to
    # the part's own directory (`mod x;` in `source` resolves there), and `deps` / `dev_deps` its Cargo
    # requirements by crate name, as the text right of `=` in Cargo.toml. `profile` is its `[profile.NAME]` settings
    # ({ "release" => { "overflow-checks" => "true" } }) and `auditable` says its own release build goes through
    # `cargo auditable`; both are nil for a part that has neither. `serve_flag` (nil for most) is a flag the part's
    # `serve` takes, { name: "port", env: "MCP_PORT", default: "8765", placeholder: "PORT" }: the module then has
    # `pub fn set_flag(program: &str, value: Option<String>)` and the kernel's `main` calls it with the flag's value.
    # `map` (nil for a part without one) is the dialect's own source map of `source` (host/cargo_build.rb): { "source" =>
    # the DSL file, "ranges" => [{ "from", "to" (lines of `source`), "dsl_line", "what", maybe "dsl_file" }] }.
    # `crates` (nil for a single-module part) are the part's own member crates, { path relative to the part's folder =>
    # text }: they are written under NAME/ in the composed build, and each folder holding a Cargo.toml becomes a workspace
    # member. Their manifests inherit from the workspace: `workspace_deps` is their [workspace.dependencies], { crate =>
    # requirement }. In a part with crates, a `path = "..."` in `deps` or `workspace_deps` is relative to the part's folder.
    Part = Struct.new(:source, :files, :deps, :dev_deps, :profile, :auditable, :serve_flag, :map, :crates, :workspace_deps,
                      keyword_init: true) do

      # The part of a dialect that already writes a Cargo.toml: its [dependencies], [dev-dependencies] and
      # [profile.*] lines.
      def self.from_cargo(cargo, source:, files: {}, auditable: false, serve_flag: nil, map: nil)
        sections = Hash.new { |h, k| h[k] = {} }
        section = nil
        cargo.each_line do |line|
          line = line.strip
          if (m = line.match(/\A\[([^\]]+)\]\z/))
            section = m[1]
          elsif (m = line.match(/\A([A-Za-z0-9_-]+)\s*=\s*(.+)\z/)) && (%w[dependencies dev-dependencies].include?(section) || section&.start_with?("profile."))
            sections[section][m[1]] = m[2]
          end
        end
        profile = sections.select { |k, _| k.start_with?("profile.") }.transform_keys { |k| k.delete_prefix("profile.") }
        new(source: source, files: files, deps: sections["dependencies"], dev_deps: sections["dev-dependencies"],
            profile: profile, auditable: auditable, serve_flag: serve_flag, map: map)
      end
    end

    @registry = {}
    @lsp = {}
    @lsp_domain = {}

    class << self
      # `build` is called as build.call(file, out:, emit_only:, release:) and performs the dialect's whole build.
      # `entry` is the dialect's Entry. `part` (optional) is called as part.call(file) and returns the file as a Part,
      # so a composition can place it in one crate; a dialect without it cannot be composed.
      # `schema` (optional) is the dialect's signature table, whose entries may be marked `exposes:` / `takes:` (see
      # Exposed); `read` is called as read.call(file) and returns the file's IR hash. Both are needed to take part in a
      # composition's `connect`.
      # `client` (optional) is called as client.call(file, over:, bin:, part:) for a server file that a `connect` reaches over
      # `over`, and returns plain data { source: Rust text of a module with one async fn per operation, deps: { crate =>
      # requirement text }, default_addr: the address when unset or nil }; the client resolves its address as a setting (`--<part>-addr`, then the variable, then the default) and exposes `set_addr(flag)` for the consumer's commands to hand over the flag; for a contract part there is no file: it is called as client.call(nil, over:, bin:, part:, ops:) with the contract's operations and the client has no default address; `bin` is the composed binary's name, for the "not reachable; start it with" message; `part` is the provider's part name, whose upper case + `_ADDR` names the variable that overrides its address at run time.
      def register(root:, name:, build:, entry:, part: nil, schema: nil, read: nil, client: nil, domain: nil)
        root = root.to_sym
        if (have = @registry[root])
          raise Error, "root keyword `#{root}` is already registered by dialect #{have.name}"
        end

        @registry[root] = Dialect.new(root, name, build, entry, part, schema, read, client, (domain || root).to_sym)
      end

      # The editor language server of the files whose root keyword is one of `roots` (a dialect's own `lsp`
      # subcommand): `command` is its argv, a stdio LSP server. `r2r lsp` forwards those files to it. A root belongs to one
      # server; this is a table of the dialects that have one, and a dialect without a server registers nothing.
      def register_lsp(roots:, command:, domain: nil)
        roots = Array(roots).map(&:to_sym)
        roots.each do |root|
          if (have = @lsp[root])
            raise Error, "root keyword `#{root}` already has a language server: #{have.join(" ")}"
          end
        end
        frozen = command.dup.freeze
        roots.each { |root| @lsp[root] = frozen }
        @lsp_domain[domain.to_sym] = frozen if domain
      end

      # The argv of the language server for files whose root keyword is `root`, or nil.
      def lsp_for(root) = @lsp[root.to_sym]

      # The DSL a fragment says it belongs to (`fragment dsl: :mcp do`), or nil when the text is no such fragment.
      def fragment_dsl(text)
        call = Prism.parse(text).value.statements.body.grep(Prism::CallNode).find { |n| n.receiver.nil? && n.name == :fragment }
        pairs = call&.arguments&.arguments.to_a.grep(Prism::KeywordHashNode).flat_map(&:elements).grep(Prism::AssocNode)
        value = pairs.find { |el| el.key.is_a?(Prism::SymbolNode) && el.key.unescaped == "dsl" }&.value
        value.unescaped.to_sym if value.is_a?(Prism::SymbolNode)
      end

      # The argv of the language server of the dialect a composition calls `dsl` (its domain), or nil.
      def lsp_for_dsl(dsl)
        sym = dsl.to_sym
        return @lsp_domain[sym] if @lsp_domain.key?(sym)

        dialect = @registry.each_value.find { |d| d.domain == sym }
        dialect && @lsp[dialect.root]
      end

      # The one top-level call of a source text (an editor buffer), or nil when it has none or several.
      def root_of(text)
        roots = Prism.parse(text).value.statements.body.grep(Prism::CallNode).select { |n| n.receiver.nil? }.map(&:name).uniq
        roots.first if roots.size == 1
      end

      # When `text` uses a root keyword (or `fragment dsl:`) of a known catalog dialect that is not installed/loaded,
      # returns { gem:, domain:, root: }; nil when loaded, truly unknown, or invalid.
      def missing_dialect(text)
        roots = Prism.parse(text).value.statements.body.grep(Prism::CallNode).select { |n| n.receiver.nil? }.map(&:name).uniq
        return nil unless roots.size == 1

        root = roots.first
        return nil if root == :compose

        if root == :fragment
          dsl = fragment_dsl(text)
          return nil unless dsl
          return nil if @lsp_domain.key?(dsl) || @registry.each_value.any? { |d| d.domain == dsl }

          entry = Catalog.for_domain(dsl)
          return entry && { gem: entry.gem, domain: entry.domain, root: root }
        end

        return nil if @registry.key?(root) || @lsp.key?(root)

        entry = Catalog.for_root(root)
        entry && { gem: entry.gem, domain: entry.domain, root: root }
      end

      # Why no dialect takes a source text (an editor buffer of a `.rbst` file): it has no root keyword, several, a
      # known-but-uninstalled dialect, or one no dialect has. nil when a dialect does have its root keyword.
      def no_dsl(text)
        roots = Prism.parse(text).value.statements.body.grep(Prism::CallNode).select { |n| n.receiver.nil? }.map(&:name).uniq
        have = ([:compose] + @registry.keys + @lsp.keys).uniq
        list = have.map { |root| "`#{root}`" }.join(", ")
        if roots.empty? then "no DSL declared: a .rbst file starts with the root keyword of its DSL (#{list})"
        elsif roots.size > 1 then "no DSL declared: more than one root keyword (#{roots.join(", ")}); one file is one DSL (#{list})"
        elsif (miss = missing_dialect(text))
          "dialect `#{miss[:gem]}` is not installed for `#{miss[:root]}`; run `r2r install #{miss[:gem]}`"
        elsif !have.include?(roots.first) then "no DSL implemented for the root keyword `#{roots.first}` (there is #{list})"
        end
      end

      def registered = @registry.values

      # Loads every r2r_dialect/*.rb from R2R_DIALECT_PATH, sibling checkouts, R2R_DIALECT_HOME, and installed gems.
      # Idempotent: already-loaded dialect files are skipped so hot-reloading after `r2r install` never clashes.
      def load_all(search_dir: nil)
        @loaded_files ||= {}
        Catalog.dialect_lib_dirs(search_dir: search_dir).each do |lib|
          $LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
        end
        candidates = Catalog.dialect_lib_dirs(search_dir: search_dir).flat_map { |lib| Dir[File.join(lib, "r2r_dialect", "*.rb")].sort }
        candidates.concat(Gem.find_files("r2r_dialect/*.rb"))
        candidates.uniq { |f| File.basename(f) }.each do |f|
          base = File.basename(f)
          next if @loaded_files[base]

          @loaded_files[base] = f
          require f
        end
      end

      # The dialect whose root keyword is the file's one top-level call.
      def for_file(path)
        parsed = Prism.parse_file(path)
        raise Error, "#{path}: #{parsed.errors.first.message}" if parsed.failure?

        roots = parsed.value.statements.body.grep(Prism::CallNode).select { |n| n.receiver.nil? }.map(&:name).uniq
        raise Error, "#{path}: no top-level call; a dialect file starts with its root keyword (#{known})" if roots.empty?
        raise Error, "#{path}: more than one root keyword (#{roots.join(', ')}); one file is one dialect" if roots.size > 1

        @registry.fetch(roots.first) do
          raise Error, "#{path}: no dialect registered for root keyword `#{roots.first}` (registered: #{known})"
        end
      end

      private

      def known = @registry.empty? ? "none" : @registry.values.map { |d| "`#{d.root}` (#{d.name})" }.join(", ")
    end
  end
end
