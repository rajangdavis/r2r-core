# frozen_string_literal: true

require "fileutils"
require "json"
require "prism"

module R2rCore
  # The composition file: `compose NAME do ... end` names the parts (dialect files) of one crate and what to build
  # from them. It is read with Prism, never run, and `compose` is the kernel's own root keyword (no dialect owns it).
  #
  #   compose "raj-daemon" do
  #     shapes "shapes.rbst"           # the shapes of a types file (one `shapes do shape NAME do ... end end`)
  #     shape :pair do                 # a type the kernel owns, declared here; dialect files never name it
  #       field :a, :i32
  #       field :b, :i32, optional: true
  #     end
  #     part :calc, external: true do  # not in the binary: a contract only, what the binary must be supplied with
  #       operation :add do
  #         field :a, :i32
  #       end
  #       operation :sum, takes: :pair # its fields are the shape's
  #     end
  #     part :language, external: true, command: "r2r lsp"   # not in the binary either: a language server the
  #                                    # binary starts (a stdio LSP server), reached with `over: :lsp`
  #     part :daemon, dsl: :mcp        # the dialect file daemon.rbst beside this one; `dsl:` is the dialect's domain and
  #                                    # must match the file's root keyword
  #     part :cli, "tools/cli.rbst", dsl: :cli   # a file anywhere else states where it is
  #     output :binary do
  #       serve :daemon                # `raj-daemon serve` runs this part; `serve :daemon, :indexer` names several servers:
  #                                    # `raj-daemon serve` then runs them all in one process and `raj-daemon serve indexer` one
  #       entry :cli                   # the part that takes every other command line (may be left out while only one part
  #                                    # can); every other command part runs as `raj-daemon PART ...`
  #       connect :cli, to: :daemon, over: :mcp   # read and checked against what the dialects expose (see Exposed);
  #                                               # either side may be a list of parts: `to: [:daemon, :indexer]`;
  #                                               # in a `do` block, `operation :add, takes: :pair` has the kernel
  #                                               # check that the provider's `add` takes exactly the shape's fields
  #       connect :editor, to: :language, over: :lsp   # `:lsp` is the kernel's own transport: the consumer's dialect
  #                                               # is handed the server's command and starts it itself
  #     end
  #   end
  #
  # Each part becomes a Rust module (src/<part>.rs, its extra files under src/<part>/); the kernel writes `main`
  # (MainFn.binary_lines) and a Cargo.toml that is the union of the parts' dependencies. For each `connect` the
  # provider's dialect writes the client (its `client:` registration): src/<provider>/client.rs, declared in main.rs
  # as module `<provider>_client`, with the client's dependencies merged into Cargo.toml. The consumer's dialect is
  # handed the connection when its part is written (`part.call(path, connect: [{ operations:, client:, provider: }])`)
  # and makes the operations its own commands, calling `crate::<provider>_client::<operation>`. Each such command takes an optional `--<provider>-addr` that the client resolves (flag, then `<PROVIDER>_ADDR`, then the default), so any connection also pastes the settings resolver into main.rs.
  module Compose
    # A composition error: its `diagnostic` (R2rCore::Diagnostic) says where, why and how to fix it, and the message is
    # that diagnostic rendered as text (Diagnostic#to_text) with the source lines of the composition file.
    class Error < Dialects::Error
      attr_reader :diagnostic

      def initialize(diagnostic, source_lines = nil)
        @diagnostic = diagnostic
        source_lines ||= diagnostic.path ? Compose.source_of(diagnostic.path).lines : []
        super(diagnostic.to_text(source_lines))
      end
    end

    # Where in the composition file a problem is: a Prism node or Prism::Location, a line number, or nothing.
    Site = Struct.new(:path, :at)

    # What `raise problem(CODE, site, ...), "message"` raises: Ruby asks it for the exception, and it builds the Error.
    Raiser = Struct.new(:build) do
      def exception(message = nil) = build.call(message)
    end

    # A part is a dialect file (`dialect` and `path` set, `operations` nil) or a contract only (`dialect` and `path` nil, `operations`
    # in the shape Exposed.derive returns: the part lives outside the binary and only says what it offers).
    # A contract part with a `command` (`part :language, external: true, command: "r2r lsp"`) is a program the binary
    # starts: `command` is its argv, and it has no operations (a `connect ... over: :lsp` reaches it).
    Member = Struct.new(:name, :path, :line, :dialect, :operations, :command) do
      def contract? = dialect.nil?
    end
    CONTRACT_TYPES = Exposed::FIELD_TYPES.keys.freeze
    # `serves` are the served parts in the order `serve` names them, `entry` the part that takes the bare command line
    # (nil when there is none) and `commands` the other command parts, each run as `NAME PART ...`. `outside` are the
    # server parts a `connect` names and `serve` does not: each runs elsewhere, and the binary has only its client.
    Spec = Struct.new(:name, :path, :members, :serves, :entry, :commands, :connections, :serve_site, :outside, keyword_init: true) do
      # The parts whose code is in the binary.
      def built = members.reject(&:contract?) - outside
    end

    OUTPUT_KINDS = %i[binary].freeze
    # The domains whose parts name the crate they are written with (`part :editor, dsl: :ui, crate: :gpui`): a user
    # interface may be written with more than one toolkit.
    CRATE_DOMAINS = %i[ui].freeze


    # The composed build is the shared cargo build (host/cargo_build.rb): rustc's errors in a part's module are put
    # back at the part's DSL file and line through the map `crate` writes (CargoBuild::MAP).
    # cargo_build raises it the kernel way, with the diagnostics that carry the error code; the code stays on `diagnostics`.
    class CompileError < Dialects::Error
      attr_reader :diagnostics

      def initialize(msg = nil, diagnostics: nil)
        super(msg)
        @diagnostics = diagnostics
      end
    end
    R2rCore.install(self, :cargo_build, name: "r2r")
    R2rCore.install(self, :lockfile)

    class << self
      # Whether the file's one top-level call is `compose`.
      # With `text` the file is that text (an editor buffer) instead of what is on disk.
      def file?(path, text = nil)
        parsed = parse(path, text)
        return false if parsed.failure?

        roots = parsed.value.statements.body.grep(Prism::CallNode).select { |n| n.receiver.nil? }.map(&:name).uniq
        roots == [:compose]
      end

      # Reads and checks the composition: every part resolved to its registered dialect, `serve` to a serving part.
      # With `text` the composition is that text and its errors render their snippet from it; the part files it names
      # are still read from disk.
      def read(path, text = nil)
        previous = Thread.current[:r2r_compose_text]
        Thread.current[:r2r_compose_text] = text && [path, text]
        read_source(path, text)
      ensure
        Thread.current[:r2r_compose_text] = previous
      end

      # The text of a composition file: the buffer `read` was given for it, else the disk file ("" when unreadable).
      def source_of(path)
        given = Thread.current[:r2r_compose_text]
        return given[1] if given && given[0] == path

        File.read(path, encoding: "UTF-8")
      rescue SystemCallError
        ""
      end

      # The language servers the part written in `file` is connected to, as the links `parts_of` hands it
      # ([{ provider:, over: :lsp, command: }]), for a tool that runs the part alone (a dialect's own check or dev
      # command). They are the `over: :lsp` connections of the composition file in the part file's folder that names
      # it. Only those lines and the `part` lines are read, and nothing is checked (`read` does that), so no other
      # part's dialect is needed. [] when no composition names the file.
      def servers_of(file)
        file = File.expand_path(file)
        Dir[File.join(File.dirname(file), "*.rbst")].sort.each do |path|
          next if path == file || !file?(path)

          call = parse(path, nil).value.statements.body.first
          next unless call.block.is_a?(Prism::BlockNode)

          lines = statements(call.block).grep(Prism::CallNode)
          parts = lines.select { |st| st.name == :part && args_of(st)[0].is_a?(Prism::SymbolNode) }
          named = ->(st) { args_of(st)[0].unescaped }
          mine = parts.find do |st|
            stated = args_of(st)[1]
            file == File.expand_path(stated.is_a?(Prism::StringNode) ? stated.unescaped : "#{named.call(st)}.rbst", File.dirname(path))
          end
          next unless mine

          commands = parts.to_h { |st| [named.call(st), option(args_of(st).last, "command")] }
          output = lines.find { |st| st.name == :output && st.block.is_a?(Prism::BlockNode) }
          connects = output ? statements(output.block).grep(Prism::CallNode).select { |st| st.name == :connect } : []
          return connects.flat_map do |node|
            consumers, providers, over, = connect_words(path, node)
            next [] unless over == :lsp && consumers.include?(named.call(mine))

            providers.filter_map do |p|
              { provider: p, over: :lsp, command: commands[p].unescaped.split } if commands[p].is_a?(Prism::StringNode)
            end
          end
        end
        []
      end

      # Every connection of the part written in `file`, as the links `parts_of` hands it, for a tool that runs the
      # part alone (a dialect's own check, test or dev command): its language servers as `servers_of` gives them,
      # and each other part it is connected to as { operations:, client:, provider: }. The composition file in the
      # part file's folder that names it is read and checked (`read`), so the dialect of every part it names has to
      # be registered. [] when no composition names the file.
      def links_of(file)
        found = outline_beside(file) or return []
        file = File.expand_path(file)
        name = found[:parts].find { |_, part, _| part == file }[0]
        read(found[:path]).connections.select { |c| c[:consumer].name == name }.map do |c|
          next({ provider: c[:provider].name, over: :lsp, command: c[:provider].command }) if c[:over] == :lsp

          { operations: c[:operations], client: "#{c[:provider].name}_client", provider: c[:provider].name }
        end
      end

      # The client each connection's provider dialect writes for the part written in `file`, for a tool that runs
      # that part alone (a dialect's own check, test or dev command): { provider name => { source:, deps:,
      # default_addr: } }. The composition file in the part file's folder that names it is read and checked, as
      # links_of does. {} when no composition names the file, or it names no provider of this part.
      def clients_beside(file)
        found = outline_beside(file) or return {}
        file = File.expand_path(file)
        name = found[:parts].find { |_, part, _| part == file }[0]
        spec = read(found[:path])
        clients = clients_of(spec)
        spec.connections.select { |c| c[:consumer].name == name && c[:over] != :lsp }
            .filter_map { |c| [c[:provider].name, clients[c[:provider]]] if clients[c[:provider]] }.to_h
      end

      # A composition file lightly read, for a tool that shows what it is made of (a language server's symbols):
      # { path:, name:, entry: the part its `entry` names (nil when none), parts: [[name, file, line], ...] }, `file`
      # nil for a part outside the binary. Only the `part` and `entry` lines are read and nothing is checked, as for
      # `servers_of`. nil when the file is no `compose NAME do ... end`.
      def outline(path)
        call = parse(path, nil).value.statements.body.first
        return nil unless call.is_a?(Prism::CallNode) && call.block.is_a?(Prism::BlockNode) && args_of(call)[0].is_a?(Prism::SymbolNode)

        lines = statements(call.block).grep(Prism::CallNode)
        parts = lines.select { |st| st.name == :part && args_of(st)[0].is_a?(Prism::SymbolNode) }.map do |st|
          args = args_of(st)
          stated = args[1].is_a?(Prism::StringNode) ? args[1].unescaped : "#{args[0].unescaped}.rbst"
          outside = st.block || option(args.last, "external")
          [args[0].unescaped, outside ? nil : File.expand_path(stated, File.dirname(path)), st.location.start_line]
        end
        output = lines.find { |st| st.name == :output && st.block.is_a?(Prism::BlockNode) }
        entry = output && statements(output.block).grep(Prism::CallNode).find { |st| st.name == :entry }
        named = entry && args_of(entry)[0]
        { path: path, name: args_of(call)[0].unescaped, entry: (named.unescaped if named.is_a?(Prism::SymbolNode)), parts: parts }
      end

      # The outline of the composition file in `file`'s folder that names it as a part, or nil when none does.
      def outline_beside(file)
        file = File.expand_path(file)
        Dir[File.join(File.dirname(file), "*.rbst")].sort.each do |path|
          next if path == file || !file?(path)

          found = outline(path)
          return found if found && found[:parts].any? { |_, part, _| part == file }
        end
        nil
      end

      def parse(path, text) = text ? Prism.parse(text, filepath: path) : Prism.parse_file(path)


      def read_source(path, text)
        parsed = parse(path, text)
        raise problem("E-COMPOSE-SYNTAX", where(path, parsed.errors.first.location)), parsed.errors.first.message if parsed.failure?

        top = parsed.value.statements.body
        call = top.first
        unless top.size == 1 && call.is_a?(Prism::CallNode) && call.name == :compose && call.receiver.nil?
          raise problem("E-COMPOSE-ROOT", where(path, call || 1)), "a composition file is one `compose NAME do ... end`"
        end

        name = word(path, call, "compose NAME do")
        unless name.match?(/\A[a-z][a-z0-9_-]*\z/)
          raise problem("E-COMPOSE-CRATE-NAME", where(path, call)), "crate name `#{name}` must be lowercase letters, digits, `_` or `-`, starting with a letter"
        end
        raise problem("E-COMPOSE-NO-BLOCK", where(path, call)), "`compose` needs a do block" unless call.block.is_a?(Prism::BlockNode)

        members = []
        shapes = {}
        output = nil
        statements(call.block).each do |st|
          case call_name(path, st, "compose")
          when :part then members << part(path, st, members, shapes)
          when :shape then declare(path, shapes, shape(path, st), st)
          when :shapes then shapes_file(path, st).each { |s| declare(path, shapes, s, st) }
          when :output
            raise problem("E-COMPOSE-DUPLICATE-OUTPUT", where(path, st)), "more than one `output`" if output

            output = output(path, st)
          else
            raise problem("E-COMPOSE-UNKNOWN-STATEMENT", where(path, st.message_loc), suggest: [st.name.to_s, %w[part shape shapes output]]),
                  "unknown statement `#{st.name}` in compose (expected `part`, `shape`, `shapes` or `output`)"
          end
        end
        raise problem("E-COMPOSE-NO-OUTPUT", where(path, call)), "no `output` block (add `output :binary do serve PART end`)" unless output

        spec(path, name, members, shapes, *output)
      end

      # The crate for a composition as { relative path => text }.
      def crate(spec, parts = nil, clients = clients_of(spec))
        parts ||= parts_of(spec, clients)
        files = {}
        parts.each do |m, part|
          files["src/#{m.name}.rs"] = part.source
          part.files.each { |rel, text| files["src/#{m.name}/#{rel}"] = text }
          (part.crates || {}).each { |rel, text| files["#{m.name}/#{rel}"] = text }
        end

        clients.each { |m, client| files["src/#{m.name}/client.rs"] = client[:source] }
        files["src/main.rs"] = main_rs(spec, clients.keys, parts)
        files["Cargo.toml"] = cargo(spec, parts, clients)
        files[Toolchain::FILE] = Toolchain::TEXT
        map = source_map(parts)
        files[CargoBuild::MAP] = "#{JSON.pretty_generate(map)}\n" unless map["ranges"].empty?
        files
      end

      # `r2r build compose.rbst`: write the crate and, unless emit_only, cargo build it. Returns false when cargo fails.
      def build(path, out: nil, emit_only: false, release: false)
        spec = read(path)
        out ||= File.join("build", spec.name)
        clients = clients_of(spec)
        parts = parts_of(spec, clients)
        crate(spec, parts, clients).each do |rel, text|
          target = File.join(out, rel)
          FileUtils.mkdir_p(File.dirname(target))
          File.write(target, text) unless File.exist?(target) && File.read(target) == text
        end
        custom_lock = ENV["R2R_LOCK"]
        locked = false
        if custom_lock && !custom_lock.empty?
          lock = File.expand_path(custom_lock)
          unless File.exist?(lock)
            raise CompileError.new(m = "r2r: R2R_LOCK points at #{lock}, which does not exist; run make vet-lock first",
                                   diagnostics: [Diagnostic.new(message: m, code: "E-LOCK")])
          end
          Lockfile.pin(out, lock)
          locked = true
        else
          warn "r2r: composed crate #{spec.name} is outside the vetted dependency set, so dependencies are not pinned " \
               "and cargo runs without --locked"
        end
        return true if emit_only

        auditable = release && parts.values.any?(&:auditable)
        if auditable && !IO.popen(%w[cargo --list], &:read).match?(/^\s+auditable\b/)
          warn "r2r: --release builds with cargo auditable; install it: cargo install cargo-auditable --locked"
          return false
        end
        CargoBuild.run(out, release: release, command: build_command(release, auditable, locked: locked))
      end

      private

      # The parts' source maps as one: each range of a part's module names that module file and the part's DSL file.
      def source_map(parts)
        { "source" => nil,
          "ranges" => parts.flat_map do |m, part|
            part.map.to_h.fetch("ranges", []).map { |r| { "file" => "src/#{m.name}.rs", "dsl_file" => part.map["source"] || m.path }.merge(r) }
          end }
      end

      # The client each connection's provider dialect writes: { provider member => { source:, deps:, default_addr: } } (`default_addr` is nil for a contract part).
      def clients_of(spec)
        spec.connections.select { |c| c[:writer] }.to_h do |c|
          p = c[:provider]
          w = c[:writer]
          [p, p.contract? ? w.client.call(nil, over: c[:over], bin: spec.name, part: p.name, ops: p.operations)
                          : w.client.call(p.path, over: c[:over], bin: spec.name, part: p.name, only: c[:operations].map { |op| op[:operation] || op[:name] })]
        end
      end

      # Each part written by its dialect. The consumer of a connection is also handed what it connects to:
      # A language server it is connected to (`over: :lsp`) is `{ provider:, over: :lsp, command: }`, the server's argv; any other connection is
      # `connect: [{ operations:, client: "<provider>_client", provider: "<provider>", addr_var:, default_addr: }]` (the variable that overrides the provider's address, and the address it has when unset: nil for a contract part); other parts are called with the path alone.
      def parts_of(spec, clients = clients_of(spec))
        spec.built.to_h do |m|
          links = spec.connections.select { |c| c[:consumer] == m }.map do |c|
            next({ provider: c[:provider].name, over: :lsp, command: c[:provider].command }) if c[:over] == :lsp

            { operations: c[:operations], client: "#{c[:provider].name}_client", provider: c[:provider].name,
              addr_var: "#{c[:provider].name.upcase}_ADDR", default_addr: clients[c[:provider]][:default_addr] }
          end
          [m, links.empty? ? m.dialect.part.call(m.path) : m.dialect.part.call(m.path, connect: links)]
        end
      end

      # A release build is the one that gets deployed: when a part's own release build goes through cargo auditable,
      # so does the composed one (the binary carries its dependency list).
      def build_command(release, auditable, locked: false)
        ["cargo", *(auditable ? %w[auditable build] : %w[build]), *("--locked" if locked), "-q", *("--release" if release)]
      end

      # `part NAME, dsl: DSL` is the file NAME.rbst beside the composition file; a file anywhere else (in a folder, or
      # under another name) is stated: `part NAME, "dir/file.rbst", dsl: DSL`. A part with `external: true` and a
      # block is not in the binary (see contract_part).
      def part(path, st, members, shapes = {})
        args = args_of(st)
        usage = "`part NAME, dsl: DSL` reads NAME.rbst beside this file; a file elsewhere is `part NAME, \"dir/file.rbst\", dsl: DSL`"
        raise problem("E-COMPOSE-PART-USAGE", where(path, st)), usage unless args[0].is_a?(Prism::SymbolNode)
        return contract_part(path, st, members, args, shapes) if st.block || option(args.last, "external")

        stated = args[1] if args[1].is_a?(Prism::StringNode)
        opts = args[stated ? 2 : 1]
        raise problem("E-COMPOSE-PART-USAGE", where(path, st)), usage if args.size > (stated ? 3 : 2)

        name = part_name(path, st, args[0], members)
        derived = File.expand_path("#{name}.rbst", File.dirname(path))
        file = stated ? File.expand_path(stated.unescaped, File.dirname(path)) : derived
        shown = stated ? stated.unescaped : "#{name}.rbst"
        if stated && file == derived
          raise problem("E-COMPOSE-PART-FILE-REDUNDANT", where(path, stated)),
                "part `#{name}` is read from #{name}.rbst beside this file already; leave the filename out: `part :#{name}, dsl: DSL`"
        end
        unless File.file?(file)
          hint = stated ? "" : " beside this file (a file elsewhere is stated: `part :#{name}, \"dir/file.rbst\", dsl: DSL`; " \
                               "a part outside the binary is `part :#{name}, external: true do operation ... end`)"
          raise problem("E-COMPOSE-PART-NO-FILE", where(path, stated || st)), "part `#{name}`: no file #{shown}#{hint}"
        end

        dialect =
          begin
            Dialects.for_file(file)
          rescue Dialects::Error => e
            raise problem("E-COMPOSE-PART-DIALECT", where(path, stated || st)), "part `#{name}`: #{e.message}"
          end
        if opts.nil?
          raise problem("E-COMPOSE-PART-NEEDS-DSL", where(path, st)),
                "part `#{name}` needs its DSL: `part :#{name}, #{"\"#{shown}\", " if stated}dsl: :#{dialect.domain}`"
        end

        dsl = dsl_of(opts) or raise problem("E-COMPOSE-PART-USAGE", where(path, opts)), usage
        dsl_value = option(opts, "dsl")
        unless dsl == dialect.domain

          domains = Dialects.registered.map(&:domain)
          unless domains.include?(dsl)
            raise problem("E-COMPOSE-UNKNOWN-DSL", where(path, dsl_value), suggest: [dsl.to_s, domains.map(&:to_s)], prefix: ":"),
                  "part `#{name}`: no DSL `:#{dsl}` (known: #{domains.map { |d| ":#{d}" }.join(", ")})"
          end
          raise problem("E-COMPOSE-DSL-MISMATCH", where(path, dsl_value), choose: [dialect.domain.to_s], prefix: ":"),
                "part `#{name}`: `dsl: :#{dsl}`, but #{shown} starts with `#{dialect.root}`, " \
                "which is `dsl: :#{dialect.domain}`"
        end
        crate_of(path, st, opts, name, stated && shown, dialect)
        unless dialect.part

          raise problem("E-COMPOSE-PART-NOT-COMPOSABLE", where(path, st)), "part `#{name}`: dialect #{dialect.name} cannot be a part of a composition"
        end

        Member.new(name, file, st.location.start_line, dialect)
      end

      # A part of a domain in CRATE_DOMAINS states the crate its dialect writes it with (`crate: :gpui`): several
      # dialects may write one domain. Any other part has no `crate:`.
      def crate_of(path, st, opts, name, shown, dialect)
        given = option(opts, "crate")
        wanted = "`part :#{name}, #{"\"#{shown}\", " if shown}dsl: :#{dialect.domain}, crate: :#{dialect.name}`"
        unless CRATE_DOMAINS.include?(dialect.domain)
          return unless given

          raise problem("E-COMPOSE-PART-CRATE-NOT-UI", where(path, given)),
                "part `#{name}`: `crate:` names the package a #{CRATE_DOMAINS.map { |d| ":#{d}" }.join(' or ')} part is written with; " \
                "a `dsl: :#{dialect.domain}` part has none, leave it out"
        end
        raise problem("E-COMPOSE-PART-NEEDS-CRATE", where(path, st)), "part `#{name}` needs its crate: #{wanted}" unless given
        return if given.is_a?(Prism::SymbolNode) && given.unescaped == dialect.name

        raise problem("E-COMPOSE-PART-CRATE-MISMATCH", where(path, given), choose: [dialect.name], prefix: ":"),
              "part `#{name}`: `crate: #{given.slice}`, but #{shown || "#{name}.rbst"} is written with #{dialect.name}: #{wanted}"
      end

      # The value node of `key:` in a keyword-argument node, or nil.

      def option(node, key)
        return unless node.is_a?(Prism::KeywordHashNode)

        node.elements.find { |e| e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) && e.key.unescaped == key }&.value
      end

      # The name of a `part`, checked: a Rust module name, not `serve`, not declared before.
      def part_name(path, st, node, members)
        name = node.unescaped
        unless name.match?(/\A[a-z][a-z0-9_]*\z/)
          raise problem("E-COMPOSE-PART-NAME", where(path, node)), "part name `#{name}` must be a Rust module name (lowercase letters, digits, `_`)"
        end
        raise problem("E-COMPOSE-PART-NAME-SERVE", where(path, node)), "part name `serve` is taken by the `serve` command" if name == "serve"
        if (have = members.find { |m| m.name == name })
          raise problem("E-COMPOSE-PART-DUPLICATE", where(path, node),
                      related: [{ path: path, line: have.line, col: 1, message: "`#{name}` is first declared" }]),
              "part `#{name}` is already declared at line #{have.line}"
        end

        name
      end

      # `part NAME, external: true do operation OP do field F, TYPE end end`: a contract only, no file and no dialect:
      # the part is not in the binary, and its block is what the binary must be supplied with. Its operations
      # are in the shape Exposed.derive returns, so a later connect can hand them to a consumer as it does a DSL part's.
      def contract_part(path, st, members, args, shapes)
        here = where(path, st)
        name = part_name(path, st, args[0], members)
        external = "`part :#{name}, external: true do operation ... end`"
        if args[1].is_a?(Prism::StringNode)
          raise problem("E-COMPOSE-PART-FILE-AND-BLOCK", here), "part `#{name}` has a file and #{st.block ? "a block" : "`external: true`"}; " \
                       "a part is a file (`part :#{name}, dsl: DSL`) or external (#{external}), not both"
        end
        if option(args.last, "dsl")
          raise problem("E-COMPOSE-CONTRACT-DSL", here), "part `#{name}` is a contract part (outside the binary), so it has no `dsl:`"
        end
        if (command = option(args.last, "command"))
          program = "`part :#{name}, external: true, command: \"r2r lsp\"`"
          argv = command.is_a?(Prism::StringNode) ? command.unescaped.split : []
          unless st.block.nil? && option(args.last, "external").is_a?(Prism::TrueNode) && args.size == 2 && args.last.elements.size == 2
            raise problem("E-COMPOSE-PART-COMMAND-USAGE", here), "part `#{name}` has a `command:`, so it is a program the binary starts and nothing else: #{program}"
          end
          raise problem("E-COMPOSE-PART-COMMAND", where(path, command)), "`command:` is the program to start and its arguments, as one string: #{program}" if argv.empty?

          return Member.new(name, nil, st.location.start_line, nil, [], argv)
        end
        raise problem("E-COMPOSE-PART-EMPTY", here), "part `#{name}` is external, so it needs a block (#{external}) or a command (`part :#{name}, external: true, command: \"r2r lsp\"`)" unless st.block.is_a?(Prism::BlockNode)

        unless option(args.last, "external").is_a?(Prism::TrueNode)
          raise problem("E-COMPOSE-PART-NEEDS-EXTERNAL", here), "part `#{name}` has a block, so it is not in the binary; say so: #{external}"
        end

        seen = {}
        ops = statements(st.block).map do |op|
          unless op.is_a?(Prism::CallNode) && op.receiver.nil? && op.name == :operation
            raise problem("E-COMPOSE-CONTRACT-STATEMENT", where(path, op)), "unknown statement in contract part `#{name}` (expected `operation NAME do ... end`)"
          end

          takes = option(args_of(op)[1], "takes")
          unless args_of(op).size == (takes ? 2 : 1)
            raise problem("E-COMPOSE-OPERATION-USAGE", where(path, op)), "expected `operation NAME do ... end` or `operation NAME, takes: SHAPE`"
          end
          if takes && op.block
            raise problem("E-COMPOSE-OPERATION-USAGE", where(path, op)), "an operation names a shape (`takes: SHAPE`) or declares its fields in a block, not both"
          end

          op_name = contract_name(path, op, "operation NAME do ... end")
          if (line = seen[op_name])
            raise problem("E-COMPOSE-OPERATION-DUPLICATE", where(path, op),
                      related: [{ path: path, line: line, col: 1, message: "`#{op_name}` is first declared" }]),
              "operation `#{op_name}` is already declared at line #{line} in part `#{name}`"
          end

          seen[op_name] = op.location.start_line
          unless op.block.nil? || op.block.is_a?(Prism::BlockNode)
            raise problem("E-COMPOSE-OPERATION-USAGE", where(path, op)), "expected `operation NAME do ... end`"
          end

          input = takes ? shape_named(path, takes, shapes)[:fields].map(&:dup) : contract_fields(path, op, "operation `#{op_name}`")
          { name: op_name, about: "Calls `#{op_name}` of the contract part `#{name}`.", input: input,
            output: nil, effect: :write, source: "#{File.basename(path)}:#{op.location.start_line}" }
        end
        Member.new(name, nil, st.location.start_line, nil, Exposed.check(ops))
      end

      # The `field NAME, TYPE` / `field NAME, TYPE, optional: true` lines of a block, as [{ name:, type:, optional: }];
      # `inside` says whose block it is ("operation `add`", "shape `edit`").
      def contract_fields(path, op, inside)
        seen = {}
        (op.block ? statements(op.block) : []).map do |f|
          unless f.is_a?(Prism::CallNode) && f.receiver.nil? && f.name == :field
            raise problem("E-COMPOSE-FIELD-STATEMENT", where(path, f)), "unknown statement in #{inside} (expected `field NAME, TYPE`)"
          end

          args = args_of(f)
          optional = args.size == 3 && option(args[2], "optional").is_a?(Prism::TrueNode) && args[2].elements.size == 1
          unless (args.size == 2 || optional) && args[1].is_a?(Prism::SymbolNode) && f.block.nil?
            raise problem("E-COMPOSE-FIELD-USAGE", where(path, f)), "expected `field NAME, TYPE` or `field NAME, TYPE, optional: true` (TYPE is one of #{CONTRACT_TYPES.map { |t| ":#{t}" }.join(", ")})"
          end

          name = contract_name(path, f, "field NAME, TYPE")
          if (line = seen[name])
            raise problem("E-COMPOSE-FIELD-DUPLICATE", where(path, f),
                      related: [{ path: path, line: line, col: 1, message: "`#{name}` is first declared" }]),
              "field `#{name}` is already declared at line #{line} in #{inside}"
          end
          unless CONTRACT_TYPES.include?(args[1].unescaped)
            raise problem("E-COMPOSE-FIELD-TYPE", where(path, args[1]), suggest: [args[1].unescaped, CONTRACT_TYPES], prefix: ":"),
                  "field `#{name}` has unknown type `#{args[1].unescaped}` " \
                  "(types: #{CONTRACT_TYPES.map { |t| ":#{t}" }.join(", ")})"
          end

          seen[name] = f.location.start_line
          { name: name, type: args[1].unescaped, optional: optional }
        end
      end

      # `shape NAME do field F, TYPE ... end`: a type the kernel owns, as { name:, fields:, path:, line: } (fields as
      # contract_fields gives them). Shapes.differences compares it with an operation's input.
      def shape(path, st)
        unless args_of(st).size == 1 && st.block.is_a?(Prism::BlockNode)
          raise problem("E-COMPOSE-SHAPE-USAGE", where(path, st)), "expected `shape NAME do field NAME, TYPE ... end`"
        end

        name = contract_name(path, st, "shape NAME do ... end")
        { name: name, fields: contract_fields(path, st, "shape `#{name}`"), path: path, line: st.location.start_line }
      end

      # Adds a shape to the table; `st` is the composition's statement that brought it (a `shape`, or the `shapes`
      # line of a types file).
      def declare(path, shapes, shape, st)
        if (have = shapes[shape[:name]])
          raise problem("E-COMPOSE-SHAPE-DUPLICATE", where(path, st),
                        related: [{ path: have[:path], line: have[:line], col: 1, message: "`#{shape[:name]}` is first declared" }]),
                "shape `#{shape[:name]}` is already declared at #{File.basename(have[:path])}:#{have[:line]}"
        end

        shapes[shape[:name]] = shape
      end

      # `shapes "file.rbst"`: the shapes of a types file, which is one `shapes do shape NAME do ... end ... end`.
      def shapes_file(path, st)
        args = args_of(st)
        unless args.size == 1 && args[0].is_a?(Prism::StringNode) && st.block.nil?
          raise problem("E-COMPOSE-SHAPES-USAGE", where(path, st)), "expected `shapes \"file.rbst\"` (a types file beside this one), or declare one here with `shape NAME do ... end`"
        end

        file = File.expand_path(args[0].unescaped, File.dirname(path))
        raise problem("E-COMPOSE-SHAPES-NO-FILE", where(path, args[0])), "`shapes`: no file #{args[0].unescaped}" unless File.file?(file)

        parsed = Prism.parse_file(file)
        raise problem("E-COMPOSE-SYNTAX", where(file, parsed.errors.first.location)), parsed.errors.first.message if parsed.failure?

        top = parsed.value.statements.body
        root = top.first
        unless top.size == 1 && root.is_a?(Prism::CallNode) && root.name == :shapes && root.receiver.nil? && root.arguments.nil? && root.block.is_a?(Prism::BlockNode)
          raise problem("E-COMPOSE-SHAPES-ROOT", where(file, root || 1)), "a types file is one `shapes do shape NAME do ... end ... end`"
        end

        found = {}
        statements(root.block).each do |inner|
          unless inner.is_a?(Prism::CallNode) && inner.receiver.nil? && inner.name == :shape
            raise problem("E-COMPOSE-SHAPES-STATEMENT", where(file, inner)), "unknown statement in `shapes` (expected `shape NAME do field NAME, TYPE ... end`)"
          end

          declare(file, found, shape(file, inner), inner)
        end
        found.values
      end

      # The shape a `takes: SHAPE` value names.
      def shape_named(path, node, shapes)
        raise problem("E-COMPOSE-TAKES-USAGE", where(path, node)), "`takes:` names a shape, as a symbol: `takes: :NAME`" unless node.is_a?(Prism::SymbolNode)

        shapes[node.unescaped] or
          raise problem("E-COMPOSE-UNKNOWN-SHAPE", where(path, node), suggest: [node.unescaped, shapes.keys], prefix: ":"),
                "no shape `#{node.unescaped}` is declared above this line " \
                "(shapes: #{shapes.empty? ? "none; declare one with `shape :#{node.unescaped} do field NAME, TYPE end`" : shapes.keys.join(", ")})"
      end

      # The `operation OP, takes: SHAPE` lines of a `connect ... do` block, as [{ op:, shape:, line: }]: OP is an
      # operation as the consumer sees it (after `resolve`), and its input must satisfy the shape.
      def takes(path, block, shapes)
        seen = {}
        (block ? statements(block) : []).select { |st| operation_line?(st) }.map do |st|
          args = args_of(st)
          value = option(args[1], "takes")
          unless args.size == 2 && args[0].is_a?(Prism::SymbolNode) && value && args[1].elements.size == 1 && st.block.nil?
            raise problem("E-COMPOSE-TAKES-USAGE", where(path, st)), "expected `operation OP, takes: SHAPE` (inside `connect` an operation is the provider's; its fields are declared there)"
          end

          op = args[0].unescaped
          if (line = seen[op])
            raise problem("E-COMPOSE-TAKES-DUPLICATE", where(path, st), related: [{ path: path, line: line, col: 1, message: "`#{op}` is first given a shape" }]),
                  "`operation :#{op}` is already given a shape at line #{line}"
          end

          seen[op] = st.location.start_line
          { op: op, shape: shape_named(path, value, shapes), line: st.location.start_line }
        end
      end

      def operation_line?(st) = st.is_a?(Prism::CallNode) && st.receiver.nil? && st.name == :operation

      # Refuses an `operation OP, takes: SHAPE` line of a connect whose operation is missing or does not satisfy the shape.
      def satisfied(path, takes, made)
        ops = made.flat_map { |l| l[:operations].map { |op| [op, l[:provider]] } }
        takes.each do |t|
          here = where(path, t[:line])
          op, provider = ops.find { |o, _| o[:name] == t[:op] }
          unless op
            raise problem("E-COMPOSE-TAKES-OPERATION", here), "`operation :#{t[:op]}`: this connect has no operation `#{t[:op]}` (it has: #{ops.map { |o, _| o[:name] }.join(", ")})"
          end

          shape = t[:shape]
          differs = Shapes.differences(shape, op[:input])
          next if differs.empty?

          file, line = op[:source].split(":")
          raise problem("E-COMPOSE-SHAPE-UNSATISFIED", here,
                        related: [{ path: provider.path || path, line: line.to_i, col: 1, message: "`#{op[:operation] || op[:name]}` is declared" },
                                  { path: shape[:path], line: shape[:line], col: 1, message: "shape `#{shape[:name]}` is declared" }]),
                "operation `#{t[:op]}` takes shape `#{shape[:name]}`, but part `#{provider.name}` (#{file}:#{line}) disagrees: #{differs.join("; ")}; " \
                "fix: change the fields at #{file}:#{line} to match, or change shape `#{shape[:name]}` (#{File.basename(shape[:path])}:#{shape[:line]})"
        end
      end

      # The first argument of an `operation`, `shape` or `field` call, a lowercase Rust-style name.
      def contract_name(path, node, usage)
        arg = args_of(node)[0]
        unless arg.is_a?(Prism::SymbolNode) || arg.is_a?(Prism::StringNode)
          raise problem("E-COMPOSE-NAME-EXPECTED", where(path, node)), "expected `#{usage}` with a name"
        end
        name = arg.unescaped
        unless name.match?(/\A[a-z][a-z0-9_]*\z/)
          raise problem("E-COMPOSE-NAME-FORMAT", where(path, arg)), "`#{node.name} #{name}`: a name is lowercase letters, digits and `_`, starting with a letter"
        end

        name
      end

      # The domain named by a part's `dsl: NAME` argument, or nil when the argument is anything else.
      # The `dsl:` of a part's options, which are `dsl:` and maybe `crate:` (checked by crate_of), each once.
      def dsl_of(opts)
        return unless opts.is_a?(Prism::KeywordHashNode)

        keys = opts.elements.map { |e| e.key.unescaped if e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) }
        return unless keys.include?("dsl") && keys.uniq.size == keys.size && (keys - %w[dsl crate]).empty?

        value = option(opts, "dsl")
        value.unescaped.to_sym if value.is_a?(Prism::SymbolNode)
      end


      # The statements of an output block, as [[served part names, node], connects, [entry part name, node] or nil]
      # (connects: its `connect` nodes).
      def output(path, st)
        kind = word(path, st, "output :binary do")
        unless OUTPUT_KINDS.include?(kind.to_sym)
          raise problem("E-COMPOSE-OUTPUT-KIND", where(path, args_of(st)[0]), suggest: [kind, OUTPUT_KINDS.map(&:to_s)], prefix: ":"),
              "`output :#{kind}` is not built yet (only :binary)"
        end
        raise problem("E-COMPOSE-OUTPUT-NO-BLOCK", where(path, st)), "`output` needs a do block" unless st.block.is_a?(Prism::BlockNode)

        serve = nil
        entry = nil
        connects = []
        statements(st.block).each do |inner|
          case call_name(path, inner, "output")
          when :serve
            raise problem("E-COMPOSE-DUPLICATE-SERVE", where(path, inner)), "more than one `serve` (name every served part in one: `serve A, B`)" if serve

            serve = [words(path, inner, "serve PART, ..."), inner]
          when :entry
            raise problem("E-COMPOSE-DUPLICATE-ENTRY", where(path, inner)), "more than one `entry`" if entry

            entry = [word(path, inner, "entry PART"), inner]
          when :connect then connects << inner
          else
            raise problem("E-COMPOSE-UNKNOWN-STATEMENT", where(path, inner.message_loc), suggest: [inner.name.to_s, %w[serve entry connect]]),
                  "unknown statement `#{inner.name}` in output (expected `serve`, `entry` or `connect`; " \
                  "to give a CLI the server's operations as commands use `connect CLI, to: SERVER, over: :mcp`)"
          end
        end
        [serve || [[], st], connects, entry]
      end

      def spec(path, name, members, shapes, serve, connects, entry)
        targets, node = serve
        here = where(path, node)
        parts = "(parts: #{members.map(&:name).join(', ')})"
        serves = targets.map do |target|
          raise problem("E-COMPOSE-SERVE-TWICE", where(path, symbol_in(node, target))), "`serve` names part `#{target}` twice" if targets.count(target) > 1

          served = members.find { |m| m.name == target } or
            raise problem("E-COMPOSE-UNKNOWN-PART", where(path, symbol_in(node, target)), suggest: [target, members.map(&:name)], known: members, prefix: ":"),
                  "`serve #{target}` names no part #{parts}"
          if served.contract?
            raise problem("E-COMPOSE-SERVE-CONTRACT", where(path, symbol_in(node, target))), "`serve #{target}`: part `#{target}` is a contract part; it lives outside the binary and cannot be served"
          end
          unless served.dialect.entry.serves
            raise problem("E-COMPOSE-SERVE-NOT-SERVER", where(path, symbol_in(node, target))), "`serve #{target}`: part `#{target}` (dialect #{served.dialect.name}) is not a server"
          end
          served
        end

        # A server that a `connect` names and `serve` does not runs elsewhere: it is not a command of this binary.
        provided = connects.flat_map { |node| connect_words(path, node)[1] }
        outside = (members.reject(&:contract?) - serves).select { |m| m.dialect.entry.serves && provided.include?(m.name) }
        commands = members.reject(&:contract?) - serves - outside
        if serves.empty? && commands.all? { |m| m.dialect.entry.serves }
          raise problem("E-COMPOSE-NO-SERVE", here), "`output :binary` needs `serve PART` (or a command part, that takes the command line, when it only " \
                       "consumes a contract part)"
        end
        if (extra = commands.find { |m| m.dialect.entry.serves })
          raise problem("E-COMPOSE-SERVER-NOT-SERVED", where(path, extra.line)), "part `#{extra.name}` is a server that `serve` does not name; " \
                       "write `serve #{(targets + [extra.name]).map { |t| ":#{t}" }.join(', ')}`"
        end
        listening(here, serves)

        first = commands.first
        if entry
          target, node = entry
          first = members.find { |m| m.name == target } or
            raise problem("E-COMPOSE-UNKNOWN-PART", where(path, symbol_in(node, target)), suggest: [target, members.map(&:name)], known: members, prefix: ":"),
                  "`entry #{target}` names no part #{parts}"
          if first.contract?
            raise problem("E-COMPOSE-ENTRY-CONTRACT", where(path, symbol_in(node, target))), "`entry #{target}`: part `#{target}` is a contract part; it lives outside the binary and cannot take the command line"
          end
          if serves.include?(first)
            raise problem("E-COMPOSE-ENTRY-SERVED", where(path, symbol_in(node, target))), "`entry #{target}`: part `#{target}` is a `serve` part; `entry` names the part " \
                         "that takes every other command line"
          end
        elsif commands.size > 1
          raise problem("E-COMPOSE-ENTRY-AMBIGUOUS", where(path, commands[1].line)), "parts #{commands.map { |m| "`#{m.name}`" }.join(' and ')} can each take the " \
                       "command line; name one in `output` with `entry :#{first.name}` (the others then run as `#{name} PART ...`)"
        end
        commands -= [first]
        commands.each do |m|
          next if m.dialect.entry.from

          raise problem("E-COMPOSE-PART-NOT-COMMAND", where(path, m.line)), "part `#{m.name}` (dialect #{m.dialect.name}) cannot run as `#{name} #{m.name} ...`; " \
                       "only the `entry` part can be of that dialect"
        end

        declared = {}
        links = connects.flat_map do |node|
          consumers, providers, over, resolves = connect_words(path, node)
          shaped = takes(path, node.block, shapes)
          resolves.each do |r|
            next if providers.include?(r[:from])

            raise problem("E-COMPOSE-RESOLVE-PROVIDER", where(path, r[:line])), "`resolve :#{r[:op]}, from: :#{r[:from]}`: part `#{r[:from]}` is not one of this connect's " \
                         "providers (#{providers.join(", ")})"
          end
          made = consumers.product(providers).map do |pair|
            if (line = declared[pair])
              raise problem("E-COMPOSE-CONNECT-DUPLICATE", where(path, node),
                      related: [{ path: path, line: line, col: 1, message: "the first `connect` is declared" }]),
              "`connect #{pair[0]}, to: #{pair[1]}` is already declared at line #{line}"
            end

            declared[pair] = node.location.start_line
            link(path, members, serves, node, *pair, over, resolves)
          end
          satisfied(path, shaped, made)
          made
        end
        shared(path, links)
        shadowed(path, first, commands, links) if first
        Spec.new(name: name, path: path, members: members, serves: serves, entry: first, commands: commands, connections: links,
                 serve_site: here, outside: outside)
      end

      # Parts served together share one process: two of them on the same port, or two on standard input and output,
      # are refused. A part whose dialect does not say where it listens (no `port` in its schema) is not checked.
      def listening(here, serves)
        seen = {}
        serves.each do |m|
          schema = m.dialect.schema
          next unless schema && m.dialect.read && Exposed.listens?(schema)

          port = Exposed.port(schema, ir_of(here, m))
          if (have = seen[port])
            how = port ? "listen on port #{port}" : "serve on standard input and output"
            raise problem("E-COMPOSE-PORT-CLASH", here), "parts `#{have}` and `#{m.name}` both #{how}; parts served together need a port each"
          end
          seen[port] = m.name
        end
      end

      # One consumer connected to several providers: an operation name two of them expose is refused, because the
      # consumer can make only one command of it.
      def shared(path, links)
        links.group_by { |l| l[:consumer] }.each do |consumer, mine|
          seen = {}
          mine.each do |l|
            l[:operations].each do |op|
              if (have = seen[op[:name]])
                raise problem("E-COMPOSE-OPERATION-SHARED", where(path, l[:line])), "operation `#{op[:name]}` is exposed by part `#{have[0]}` (#{have[1]}) and by part " \
                             "`#{l[:provider].name}` (#{op[:source]}); part `#{consumer.name}` can take only one of them; " \
                             "to settle it write `resolve :#{op[:operation] || op[:name]}, from: :#{l[:provider].name}, as: :NEW_NAME` " \
                             "(or `hide: true`) in a `connect ... do` block"
              end
              seen[op[:name]] = [l[:provider].name, op[:source]]
            end
          end
        end
      end

      # `NAME PART ...` runs a command part, so a command of the entry part with a part's name could never be reached.
      def shadowed(path, entry, commands, links)
        return if commands.empty?

        schema = entry.dialect.schema
        own = schema && entry.dialect.read ? Exposed.declarations(schema, ir_of(where(path, entry.line), entry), entry.path) : []
        taken = links.select { |l| l[:consumer] == entry }.flat_map { |l| l[:operations] }
        names = (own + taken).to_h { |d| [d[:name], d[:source]] }
        commands.each do |m|
          next unless (source = names[m.name])

          raise problem("E-COMPOSE-PART-SHADOWS-COMMAND", where(path, m.line)), "part `#{m.name}` is named like the command `#{m.name}` (#{source}) of the entry part " \
                       "`#{entry.name}`; rename one of them"
        end
      end

      # `connect CONSUMER, to: PROVIDER, over: TRANSPORT`, checked: the provider's dialect marks a keyword that exposes
      # operations and its IR meets what the transport needs, the consumer's dialect takes them, no name clashes and
      # every input type can be taken. Returns { consumer:, provider:, over:, line:, operations: } (members, symbol).
      def link(path, members, serves, node, consumer, provider, over, resolves = [])
        here = where(path, node)
        parts = "(parts: #{members.map(&:name).join(", ")})"
        cm = members.find { |m| m.name == consumer } or
          raise problem("E-COMPOSE-UNKNOWN-PART", where(path, symbol_in(args_of(node)[0], consumer)), suggest: [consumer, members.map(&:name)], known: members, prefix: ":"),
                "`connect #{consumer}` names no part #{parts}"
        pm = members.find { |m| m.name == provider } or
          raise problem("E-COMPOSE-UNKNOWN-PART", where(path, symbol_in(args_of(node)[1], provider)), suggest: [provider, members.map(&:name)], known: members, prefix: ":"),
                "`to: #{provider}` names no part #{parts}"
        raise problem("E-COMPOSE-CONNECT-SELF", here), "part `#{consumer}` cannot connect to itself" if cm == pm
        if cm.contract?
          raise problem("E-COMPOSE-CONNECT-CONTRACT-CONSUMER", here), "part `#{consumer}` is a contract part; it lives outside the binary and cannot connect to another part"
        end

        cschema = cm.dialect.schema || {}
        return server_link(path, node, cm, pm, cschema, resolves) if over == :lsp
        if pm.command
          raise problem("E-COMPOSE-TRANSPORT-UNREACHABLE", here), "part `#{provider}` is a program the binary starts (`command:`), a language server; " \
                       "it can be reached over :lsp: `connect :#{consumer}, to: :#{provider}, over: :lsp`"
        end
        if pm.contract?

          # The client of a contract part is written by the dialect whose domain is the transport (`over: :mcp`).
          writer = Dialects.registered.find { |d| d.domain == over }
          raise problem("E-COMPOSE-TRANSPORT-UNKNOWN", here), "part `#{provider}` cannot be reached over :#{over}: no registered DSL has that domain" unless writer
          raise problem("E-COMPOSE-TRANSPORT-NO-CLIENT", here), "part `#{provider}` cannot be reached over :#{over}: DSL `:#{over}` (dialect #{writer.name}) cannot write a client" unless writer.client
        else
          writer = pm.dialect
          pschema = pm.dialect.schema || {}
          unless Exposed.marker(pschema, :exposes)
            raise problem("E-COMPOSE-PROVIDER-EXPOSES-NOTHING", here), "part `#{provider}` (dialect #{pm.dialect.name}) exposes no operations, so nothing can connect to it"
          end
        end
        unless Exposed.marker(cschema, :takes)
          raise problem("E-COMPOSE-CONSUMER-TAKES-NOTHING", here), "part `#{consumer}` (dialect #{cm.dialect.name}) takes no operations, so it cannot connect to another part"
        end

        if pm.contract?
          ops = pm.operations
        else
          ways = Exposed.ways(pschema)
          unless ways.include?(over)
            raise problem("E-COMPOSE-TRANSPORT-UNREACHABLE", here), "part `#{provider}` cannot be reached over :#{over} (it can be reached over #{ways.map { |w| ":#{w}" }.join(", ")})"
          end

          pir = ir_of(here, pm)
          if (hint = Exposed.unmet(pschema, pir, over))
            raise problem("E-COMPOSE-TRANSPORT-UNMET", here), "part `#{provider}` cannot be reached over :#{over}: #{hint}"
          end

          ops = guard(here) { Exposed.check(Exposed.derive(pschema, pir, pm.path)) }
        end
        ops = resolved(path, provider, ops, resolves)
        clash(here, consumer, cm, cschema, ir_of(here, cm), ops)
        untaken = Exposed.untaken(cschema, ops)
        if untaken
          op, bad = untaken
          raise problem("E-COMPOSE-FIELD-UNTAKEN", here), "operation `#{op[:name]}` (#{op[:source]}), field `#{bad[:name]}` has type `#{bad[:type]}`, " \
                       "which part `#{consumer}` (dialect #{cm.dialect.name}) cannot take (it takes: #{Exposed.takes_types(cschema).join(", ")})"
        end
        unless pm.contract? || serves.include?(pm) || pm.dialect.entry.serves
          raise problem("E-COMPOSE-PROVIDER-NOT-SERVED", here), "part `#{provider}` (dialect #{pm.dialect.name}) is not a server, so nothing can connect to it"
        end
        unless writer.client
          raise problem("E-COMPOSE-PROVIDER-NO-CLIENT", here), "part `#{provider}` (dialect #{pm.dialect.name}) cannot write a client, so nothing can connect to it"
        end

        { consumer: cm, provider: pm, over: over, line: node.location.start_line, operations: ops, writer: writer }
      end

      # `connect CONSUMER, to: SERVER, over: :lsp`: the kernel's own transport. The provider is a program the binary
      # starts (`part SERVER, external: true, command: "..."`), which has no operations: the consumer's dialect is
      # handed its command and says itself what it does with the server, so its schema must mark the taking keyword
      # `lsp: true`. No client is written (`writer` is nil).
      def server_link(path, node, cm, pm, cschema, resolves)
        here = where(path, node)
        unless pm.command
          raise problem("E-COMPOSE-LSP-NOT-A-PROGRAM", here), "`over: :lsp` reaches a language server the binary starts, and part `#{pm.name}` is none; " \
                       "declare one: `part :language, external: true, command: \"r2r lsp\"`"
        end
        _, entry = Exposed.marker(cschema, :takes)
        unless entry && entry[:lsp]
          raise problem("E-COMPOSE-CONSUMER-NO-LSP", here), "part `#{cm.name}` (dialect #{cm.dialect.name}) cannot use a language server"
        end
        resolved(path, pm.name, [], resolves)
        { consumer: cm, provider: pm, over: :lsp, line: node.location.start_line, operations: [], writer: nil }
      end

      # The provider's operations after the `resolve` lines that name it:
      # a renamed one has the new `:name` (what the consumer shows)
      # and `:operation`, the provider's own name (what the client calls); a hidden one is dropped.
      def resolved(path, provider, ops, resolves)
        resolves.select { |r| r[:from] == provider }.each do |r|
          next if ops.any? { |op| op[:name] == r[:op] }

          raise problem("E-COMPOSE-RESOLVE-OPERATION", where(path, r[:line])), "`resolve :#{r[:op]}, from: :#{provider}`: part `#{provider}` exposes no operation `#{r[:op]}` " \
                       "(it exposes: #{ops.map { |op| op[:name] }.join(", ")})"
        end
        ops.filter_map do |op|
          r = resolves.find { |x| x[:from] == provider && x[:op] == op[:name] }
          if r.nil? then op
          elsif r[:as] then op.merge(name: r[:as], operation: op[:name])
          end
        end
      end

      def clash(here, consumer, member, schema, ir, ops)
        have = Exposed.declarations(schema, ir, member.path)
        ops.each do |op|
          next unless (d = have.find { |x| x[:name] == op[:name] })

          raise problem("E-COMPOSE-OPERATION-CLASH", here), "operation `#{op[:name]}` (#{op[:source]}) clashes with `#{d[:name]}` already declared at " \
                       "#{d[:source]} in part `#{consumer}`; rename one of them"
        end
      end

      def ir_of(here, member)
        guard(here) { member.dialect.read.call(member.path) }
      end

      def guard(here)
        yield
      rescue Dialects::Error => e
        raise e if e.is_a?(Error)

        raise problem("E-COMPOSE-DIALECT", here), e.message
      end

      # [consumers, providers, transport] of `connect CONSUMER, to: PROVIDER, over: TRANSPORT`; either side is one part
      # or a list of parts, and every consumer is connected to every provider.
      def connect_words(path, node)
        args = args_of(node)
        usage = "connect CONSUMER, to: PROVIDER, over: :mcp"
        kw = args[1]
        refuse = -> { raise problem("E-COMPOSE-CONNECT-USAGE", where(path, node)), "expected `#{usage}` (CONSUMER and PROVIDER may each be a list of parts)" }
        ok = args.size == 2 && kw.is_a?(Prism::KeywordHashNode) &&
             (node.block.nil? || node.block.is_a?(Prism::BlockNode)) &&
             kw.elements.map { |e| e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) ? e.key.unescaped : nil }.sort == %w[over to]
        refuse.call unless ok

        names = lambda do |n|
          list = n.is_a?(Prism::ArrayNode) ? n.elements : [n]
          refuse.call unless !list.empty? && list.all?(Prism::SymbolNode)
          list.map(&:unescaped)
        end
        given = kw.elements.to_h { |e| [e.key.unescaped, e.value] }
        refuse.call unless given["over"].is_a?(Prism::SymbolNode)
        [names.call(args[0]), names.call(given["to"]), given["over"].unescaped.to_sym, resolves(path, node.block)]
      end

      # The `resolve OP, from: PROVIDER, as: NEW` / `resolve OP, from: PROVIDER, hide: true` lines of a `connect ... do` block, as
      # [{ op:, from:, as:, line: }] (`as:` nil when hidden). The block's `operation OP, takes: SHAPE` lines are read by `takes`; nothing else may be in it.
      def resolves(path, block)
        usage = "resolve OP, from: PROVIDER, as: NEW` or `resolve OP, from: PROVIDER, hide: true"
        seen = {}
        (block ? statements(block) : []).reject { |st| operation_line?(st) }.map do |st|
          here = where(path, st)
          unless st.is_a?(Prism::CallNode) && st.receiver.nil? && st.name == :resolve
            raise problem("E-COMPOSE-CONNECT-STATEMENT", where(path, st.is_a?(Prism::CallNode) ? st.message_loc : st), suggest: [st.respond_to?(:name) ? st.name.to_s : "", %w[resolve operation]]),
                  "unknown statement in `connect` (expected `#{usage}` or `operation OP, takes: SHAPE`)"
          end

          args = args_of(st)
          kw = args[1]
          keys = kw.is_a?(Prism::KeywordHashNode) ? kw.elements.map { |e| e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) ? e.key.unescaped : nil } : []
          unless args.size == 2 && args[0].is_a?(Prism::SymbolNode) && st.block.nil? && keys.include?("from") && (keys - %w[from as hide]).empty? && keys.uniq == keys
            raise problem("E-COMPOSE-RESOLVE-USAGE", here), "expected `#{usage}`"
          end

          given = kw.elements.to_h { |e| [e.key.unescaped, e.value] }
          unless given["from"].is_a?(Prism::SymbolNode)
            raise problem("E-COMPOSE-RESOLVE-USAGE", here), "expected `#{usage}`"
          end
          if given.key?("as") == given.key?("hide")
            raise problem("E-COMPOSE-RESOLVE-CHOICE", here), "`resolve #{args[0].unescaped}` needs exactly one of `as: NEW` or `hide: true`"
          end
          if given.key?("hide") && !given["hide"].is_a?(Prism::TrueNode)
            raise problem("E-COMPOSE-RESOLVE-HIDE", where(path, given["hide"])), "`hide:` takes `true`"
          end
          if given.key?("as") && !(given["as"].is_a?(Prism::SymbolNode) && given["as"].unescaped.match?(/\A[a-z][a-z0-9_]*\z/))
            raise problem("E-COMPOSE-RESOLVE-AS", where(path, given["as"])), "`as:` takes a name made of lowercase letters, digits and `_`, as a symbol"
          end

          op = args[0].unescaped
          from = given["from"].unescaped
          if (line = seen[[op, from]])
            raise problem("E-COMPOSE-RESOLVE-DUPLICATE", here,
                      related: [{ path: path, line: line, col: 1, message: "the first `resolve` is declared" }]),
              "`resolve :#{op}, from: :#{from}` is already declared at line #{line}"
          end

          seen[[op, from]] = st.location.start_line
          { op: op, from: from, as: given["as"]&.unescaped, line: st.location.start_line }
        end
      end

      def main_rs(spec, providers = [], parts = {})
        pair = ->(m) { [m.name, m.dialect.entry] }
        flags = parts.to_h { |m, part| [m.name, part.serve_flag] }.compact
        lines = begin
          MainFn.binary_lines(serves: spec.serves.map(&pair), entry: spec.entry && pair.call(spec.entry),
                              commands: spec.commands.map(&pair), program: spec.name, flags: flags)
        rescue MainFn::Error => e
          notes = e.parts.filter_map do |n|
            m = spec.members.find { |k| k.name == n }
            { path: spec.path, line: m.line, col: 1, message: "`#{n}` is declared" } if m
          end
          raise problem(e.code, spec.serve_site, related: notes), e.message
        end
        # the setting resolver, one copy, when a served part's flag or a client's address needs it
        resolver = flags.empty? && providers.empty? ? [] : [Settings.runtime.rstrip, ""]
        ["// Generated by r2r from #{File.basename(spec.path)}. Do not edit.",
         *spec.built.map { |m| "mod #{m.name};" },
         *providers.flat_map { |m| ["#[path = \"#{m.name}/client.rs\"]", "mod #{m.name}_client;"] }, "", *resolver, *lines].join("\n") << "\n"
      end

      def cargo(spec, parts, clients = {})
        parts = parts.to_h { |m, part| [m, rooted(m, part)] }
        deps = merge(parts.to_a + clients.map { |m, c| [m, { deps: c[:deps] }] }, :deps)
        dev = merge(parts, :dev_deps)

        out = ["# Generated by r2r from #{File.basename(spec.path)}. Do not edit.", "[package]", "name = \"#{spec.name}\"",
               "version = \"0.1.0\"", "edition = \"2021\"", "publish = false", "", "[dependencies]",
               *deps.map { |n, (req, _)| "#{n} = #{req}" }]
        out.push("", "[dev-dependencies]", *dev.map { |n, (req, _)| "#{n} = #{req}" }) unless dev.empty?
        profiles(parts).each { |name, keys| out.push("", "[profile.#{name}]", *keys.map { |k, (v, _)| "#{k} = #{v}" }) }
        out.push("", "[workspace]")
        members = parts.flat_map { |m, part| (part.crates || {}).keys.grep(%r{(\A|/)Cargo\.toml\z}).map { |k| File.dirname("#{m.name}/#{k}") } }
        unless members.empty?
          out.push("resolver = \"2\"", "members = [", *members.map { |d| "    \"#{d}\"," }, "]", "",
                   "[workspace.package]", "edition = \"2021\"", "version = \"0.1.0\"", "publish = false", "",
                   "[workspace.dependencies]", *merge(parts, :workspace_deps).map { |n, (req, _)| "#{n} = #{req}" })
        end
        "#{out.join("\n")}\n"
      end

      # A part with its own crates states its `path = "..."` requirements from its own folder; the composed
      # Cargo.toml is one folder up, beside every part's folder. A whole path (a crate elsewhere on the machine) stays.
      def rooted(m, part)
        return part unless part.crates

        under = ->(reqs) { reqs&.transform_values { |req| req.sub(/\bpath\s*=\s*"([^"\/][^"]*)"/) { "path = \"#{m.name}/#{Regexp.last_match(1)}\"" } } }
        part.dup.tap do |p|
          p.deps = under.call(p.deps)
          p.workspace_deps = under.call(p.workspace_deps)
        end
      end


      # The union of the parts' requirements: the same crate asked for twice must agree on everything but its
      # features, which are unioned. Returns { crate => [requirement text, part that asked first] }.
      def merge(parts, kind)
        merged = {}
        parts.each do |m, part|
          (part[kind] || {}).each do |crate, req|
            unless (have = merged[crate])
              merged[crate] = [req, m.name]
              next
            end

            old_pairs, old_features = requirement(have[0])
            pairs, features = requirement(req)
            if old_pairs != pairs
              raise problem("E-COMPOSE-CRATE-CONFLICT", where(nil, nil)), "crate `#{crate}` is #{have[0]} in part `#{have[1]}` and #{req} in part `#{m.name}`; " \
                           "different versions or settings cannot be merged into one crate"
            end
            all = old_features | features
            merged[crate] = [render(old_pairs, all), have[1]] unless all == old_features
          end
        end
        merged
      end

      # The union of the parts' [profile.*] settings: one key set to two values is refused. Returns
      # { profile => { key => [value, part that set it first] } }.
      def profiles(parts)
        merged = Hash.new { |h, k| h[k] = {} }
        parts.each do |m, part|
          (part.profile || {}).each do |name, keys|
            keys.each do |key, value|
              have = merged[name][key]
              if have && have[0] != value
                raise problem("E-COMPOSE-PROFILE-CONFLICT", where(nil, nil)), "`[profile.#{name}] #{key}` is #{have[0]} in part `#{have[1]}` and #{value} in part `#{m.name}`; " \
                             "different profile settings cannot be merged into one crate"
              end
              merged[name][key] ||= [value, m.name]
            end
          end
        end
        merged
      end

      # A Cargo requirement as [settings, features]: `"1"` or `{ version = "1", features = ["a"] }`.
      def requirement(text)
        text = text.strip
        return [{ "version" => text }, []] unless text.start_with?("{")

        features = []
        inner = text[1..-2].sub(/,?\s*features\s*=\s*\[(.*?)\]/m) do
          features = Regexp.last_match(1).scan(/"[^"]*"/)
          ""
        end
        pairs = inner.split(",").map(&:strip).reject(&:empty?).to_h { |kv| kv.split(/\s*=\s*/, 2) }
        [pairs, features]
      end

      def render(pairs, features)
        items = pairs.map { |k, v| "#{k} = #{v}" }
        items << "features = [#{features.join(', ')}]" unless features.empty?
        "{ #{items.join(', ')} }"
      end

      def statements(block) = block.body.is_a?(Prism::StatementsNode) ? block.body.body : []

      def args_of(node) = node.arguments ? node.arguments.arguments : []

      def call_name(path, node, inside)
        unless node.is_a?(Prism::CallNode) && node.receiver.nil?
          raise problem("E-COMPOSE-STATEMENT-SHAPE", where(path, node)), "unknown statement in #{inside} (expected a call such as `part` or `serve`)"
        end

        node.name
      end

      # The one symbol or string argument, as text.
      def word(path, node, usage)
        args = args_of(node)
        unless args.size == 1 && (args[0].is_a?(Prism::SymbolNode) || args[0].is_a?(Prism::StringNode))
          raise problem("E-COMPOSE-NAME-EXPECTED", where(path, node)), "expected `#{usage}` with a name"
        end

        args[0].unescaped
      end

      # Every argument as text: one or more symbols or strings.
      def words(path, node, usage)
        args = args_of(node)
        unless !args.empty? && args.all? { |a| a.is_a?(Prism::SymbolNode) || a.is_a?(Prism::StringNode) }
          raise problem("E-COMPOSE-NAMES-EXPECTED", where(path, node)), "expected `#{usage}` with one or more names"
        end

        args.map(&:unescaped)
      end

      def where(path, at) = Site.new(path, at)

      # `raise problem("E-COMPOSE-CODE", site), "message"`. `suggest: [word, names]` adds fixes that rename the token at the
      # site to the names close to `word` (`choose: names` offers exactly those) and a related note where each is declared
      # among `known` (members); `prefix` is what the token starts with (":" for a symbol).
      def problem(code, site, suggest: nil, choose: nil, known: [], prefix: "", related: [])
        Raiser.new(lambda do |message|
          source = site.path ? source_of(site.path) : ""
          names = choose || (suggest && Suggest.nearest_n(*suggest)) || []
          fixes = names.empty? || site.at.nil? ? [] : Diagnostic.suggest_fixes(source, site.at, names, prefix: prefix)
          notes = names.filter_map do |n|
            m = known.find { |k| k.name == n }
            { path: site.path, line: m.line, col: 1, message: "`#{n}` is declared" } if m
          end
          Error.new(Diagnostic.at(site.path, source, site.at, code: code, message: message.to_s, fixes: fixes,
                                                                  related: related + notes))
        end)
      end

      # The symbol `:name` among the arguments of `node` (any depth), for pointing at one name of a `serve` or `connect`.
      def symbol_in(node, name)
        found = nil
        scan = lambda do |n|
          next if n.nil? || found

          found = n if n.is_a?(Prism::SymbolNode) && n.unescaped == name
          n.compact_child_nodes.each(&scan) unless found
        end
        scan.call(node.arguments) if node.respond_to?(:arguments)
        found || node
      end
    end
  end
end
