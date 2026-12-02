# frozen_string_literal: true

require "fileutils"
require "open3"
require "prism"

module R2rCore
  module Dialects
    # Known r2r DSL dialects, workspace scanning (inferred from .rbst roots & compose.rbst), and isolated gem
    # installation into R2R_DIALECT_HOME (~/.local/share/r2r/gems) so each project only needs the DSLs it uses.
    module Catalog
      Entry = Struct.new(:gem, :domain, :roots, :dir, keyword_init: true)

      ENTRIES = [
        Entry.new(gem: "rmcp_dsl", domain: :mcp, roots: %i[mcp], dir: "rmcp_dsl"),
        Entry.new(gem: "clap_dsl", domain: :cli, roots: %i[cli], dir: "clap_dsl"),
        Entry.new(gem: "gpui_dsl", domain: :ui, roots: %i[ui], dir: "gpui_dsl"),
        Entry.new(gem: "axum_dsl", domain: :web, roots: %i[application server model controller routes concern application_controller], dir: "axum_dsl"),
        Entry.new(gem: "ratatui_dsl", domain: :tui, roots: %i[tui], dir: "ratatui_dsl"),
        Entry.new(gem: "jiff_dsl", domain: :temporal, roots: %i[temporal], dir: "jiff_dsl")
      ].freeze

      SKIP_DIRS = %w[.git .hg .svn target build node_modules vendor tmp].freeze

      module_function

      def entries = ENTRIES

      def for_root(root)
        r = root.to_sym
        ENTRIES.find { |e| e.roots.include?(r) }
      end

      def for_domain(domain)
        d = domain.to_sym
        ENTRIES.find { |e| e.domain == d }
      end

      def for_name(name)
        s = name.to_s
        sym = s.to_sym
        ENTRIES.find { |e| e.gem == s || e.domain == sym || e.roots.include?(sym) }
      end

      # Isolated gem home for dialects fetched by `r2r install`, never touching system Ruby.
      def dialect_home
        env = ENV["R2R_DIALECT_HOME"].to_s.strip
        return env unless env.empty?

        base = ENV["XDG_DATA_HOME"].to_s.strip
        base = File.join(Dir.home, ".local", "share") if base.empty?
        File.join(base, "r2r", "gems")
      end

      # Local lib directories to search for r2r_dialect/*.rb: R2R_DIALECT_PATH, sibling checkouts beside r2r-core
      # (or `search_dir`), and gems installed into dialect_home.
      def dialect_lib_dirs(search_dir: nil)
        dirs = []
        ENV["R2R_DIALECT_PATH"].to_s.split(File::PATH_SEPARATOR).each do |p|
          next if p.empty?

          dirs << (File.directory?(File.join(p, "lib")) ? File.join(p, "lib") : p)
        end
        roots = [File.expand_path("../../../..", __dir__), search_dir].compact.uniq
        roots.each do |parent|
          next unless File.directory?(parent)

          ENTRIES.each do |e|
            lib = File.join(parent, e.dir, "lib")
            dirs << lib if File.directory?(File.join(lib, "r2r_dialect"))
          end
        end
        home = dialect_home
        Dir[File.join(home, "gems", "*", "lib")].sort.each { |lib| dirs << lib if File.directory?(lib) } if File.directory?(home)
        dirs.uniq
      end

      # Infer which known dialects a folder's .rbst files (and compose.rbst parts) use.
      # Returns { entry => { files: [...], loaded: bool, has_lsp: bool } }.
      def scan_project(dir)
        found = Hash.new { |h, k| h[k] = [] }
        walk_rbst(dir) do |file|
          text = File.read(file, encoding: "UTF-8")
          rel = file.delete_prefix("#{dir}/")
          detect_in_text(text).each { |entry| found[entry] << rel unless found[entry].include?(rel) }
        rescue SystemCallError
          next
        end
        found.transform_values do |files|
          files.sort!
          entry = found.key(files)
          loaded = Dialects.registered.any? { |d| d.domain == entry.domain || entry.roots.include?(d.root) }
          has_lsp = entry.roots.any? { |r| Dialects.lsp_for(r) }
          { files: files, loaded: loaded, has_lsp: has_lsp }
        end
      end

      # Known dialect entries referenced by one .rbst source text (root keyword, fragment dsl:, or compose parts).
      def detect_in_text(text)
        entries = []
        root = Dialects.root_of(text)
        if root == :fragment
          dsl = Dialects.fragment_dsl(text)
          entries << for_domain(dsl) if dsl
        elsif root == :compose
          parsed = Prism.parse(text).value
          call = parsed.statements.body.first
          if call.is_a?(Prism::CallNode) && call.block.is_a?(Prism::BlockNode) && call.block.body.is_a?(Prism::StatementsNode)
            call.block.body.body.grep(Prism::CallNode).each do |st|
              next unless st.name == :part && st.arguments

              pairs = st.arguments.arguments.grep(Prism::KeywordHashNode).flat_map(&:elements).grep(Prism::AssocNode)
              dsl_val = pairs.find { |el| el.key.is_a?(Prism::SymbolNode) && el.key.unescaped == "dsl" }&.value
              entries << for_domain(dsl_val.unescaped) if dsl_val.is_a?(Prism::SymbolNode)
            end
          end
        elsif root
          entries << for_root(root)
        end
        entries.compact.uniq
      end

      # Installs a known dialect gem into `home` (or wires a local checkout via `path:`), then reloads Dialects.
      # Returns { gem:, home:, loaded: bool } or raises Dialects::Error.
      def install(name, path: nil, home: dialect_home)
        entry = for_name(name) or raise Dialects::Error, "unknown dialect `#{name}` (known: #{ENTRIES.map(&:gem).join(', ')})"
        FileUtils.mkdir_p(home)
        if path
          lib = File.directory?(File.join(path, "lib")) ? File.join(path, "lib") : path
          raise Dialects::Error, "no r2r_dialect/ under #{lib}" unless File.directory?(File.join(lib, "r2r_dialect"))

          $LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
        else
          out, err, st = Open3.capture3("gem", "install", "--no-document", "--install-dir", home, entry.gem)
          raise Dialects::Error, "gem install #{entry.gem} failed: #{(err.empty? ? out : err).strip}" unless st.success?
        end
        Dialects.load_all
        loaded = Dialects.registered.any? { |d| d.domain == entry.domain || entry.roots.include?(d.root) }
        { gem: entry.gem, home: home, loaded: loaded }
      end

      def walk_rbst(dir, &block)
        return unless File.directory?(dir)

        Dir.children(dir).sort.each do |name|
          full = File.join(dir, name)
          if File.directory?(full)
            next if File.symlink?(full) || SKIP_DIRS.include?(name)

            walk_rbst(full, &block)
          elsif name.end_with?(".rbst")
            block.call(full)
          end
        end
      end
      private_class_method :walk_rbst
    end
  end
end
