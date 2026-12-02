# frozen_string_literal: true

require "shellwords"
require_relative "position"
require_relative "tokens"
require_relative "uri"

module R2rCore
  module Lsp
    # Multi-language external LSP support for `R2rCore::Lsp::Forwarder`: language classification,
    # configurable server settings and resource-safety limits, project root discovery (with a hard
    # Cargo.toml guard for Rust), semantic token legend remapping, and zero-dependency Rust and
    # Markdown semantic tokens and heading symbols.
    module External
      LANGUAGES = %i[ruby rust markdown].freeze
      RUBY_EXTENSIONS = %w[.rb .rake .gemspec].freeze
      RUBY_FILENAMES = %w[Rakefile Gemfile Guardfile].freeze
      MARKDOWN_EXTENSIONS = %w[.md .markdown].freeze

      MARKDOWN_CANDIDATES = [
        ["remark-language-server", "--stdio"].freeze,
        ["marksman", "server"].freeze,
        ["markdown-oxide"].freeze
      ].freeze

      DEFAULT_COMMANDS = {
        ruby: ["ruby-lsp"].freeze,
        rust: ["rust-analyzer"].freeze,
        markdown: :auto
      }.freeze

      ENV_COMMANDS = {
        ruby: "R2R_LSP_RUBY",
        rust: "R2R_LSP_RUST",
        markdown: "R2R_LSP_MARKDOWN"
      }.freeze

      # Maps external LSP semantic token types into `R2rCore::Lsp::Tokens::TYPES`.
      TOKEN_TYPE_MAP = {
        "comment" => "comment",
        "string" => "string",
        "character" => "string",
        "char" => "string",
        "escapeSequence" => "string",
        "formatSpecifier" => "string",
        "regexp" => "string",
        "number" => "number",
        "keyword" => "keyword",
        "boolean" => "keyword",
        "modifier" => "keyword",
        "operator" => "keyword",
        "type" => "type",
        "class" => "type",
        "struct" => "type",
        "enum" => "type",
        "trait" => "type",
        "interface" => "type",
        "typeParameter" => "type",
        "builtinType" => "type",
        "namespace" => "type",
        "selfTypeKeyword" => "type",
        "union" => "type",
        "typeAlias" => "type",
        "variable" => "variable",
        "parameter" => "variable",
        "selfKeyword" => "variable",
        "lifetime" => "variable",
        "const" => "variable",
        "static" => "variable",
        "constParameter" => "variable",
        "unresolvedReference" => "variable",
        "property" => "property",
        "field" => "property",
        "symbol" => "symbol",
        "enumMember" => "symbol",
        "decorator" => "symbol",
        "attribute" => "symbol",
        "builtinAttribute" => "symbol",
        "label" => "symbol",
        "derive" => "symbol",
        "deriveHelper" => "symbol",
        "function" => "function",
        "method" => "function",
        "macro" => "function",
        "macroBang" => "function",
        "procMacro" => "function"
      }.freeze

      RUST_KEYWORDS = %w[
        as async await break const continue crate dyn else enum extern false fn for
        if impl in let loop match mod move mut pub ref return self static struct
        super trait true type unsafe use where while
      ].each_with_object({}) { |word, map| map[word] = true }.freeze

      RUST_BUILTIN_TYPES = %w[
        Self bool char str
        i8 i16 i32 i64 i128 isize
        u8 u16 u32 u64 u128 usize
        f32 f64
      ].each_with_object({}) { |word, map| map[word] = true }.freeze

      RUST_RAW_STRING_OPEN = /\G[bc]?r(#*)"/
      RUST_BYTE_CHAR_RE = /\Gb'(?:\\(?:u\{[0-9a-fA-F_]+\}|x[0-9a-fA-F]{2}|.)|[^'\\])'/
      RUST_CHAR_RE = /\G'(?:\\(?:u\{[0-9a-fA-F_]+\}|x[0-9a-fA-F]{2}|.)|[^'\\])'/
      RUST_LIFETIME_RE = /\G'(?:r#)?[A-Za-z_][A-Za-z0-9_]*/
      RUST_ATTR_RE = /\G#!?\[(?:\s*[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)*(?:\s*\])?)?/
      RUST_NUMBER_RE = /\G(?:0[xX][0-9a-fA-F_]+(?:[iu](?:8|16|32|64|128|size))?|0[bB][01_]+(?:[iu](?:8|16|32|64|128|size))?|0[oO][0-7_]+(?:[iu](?:8|16|32|64|128|size))?|[0-9][0-9_]*(?:\.(?![._A-Za-z])[0-9_]*)?(?:[eE][+-]?[0-9][0-9_]*)?(?:[iu](?:8|16|32|64|128|size)|f(?:32|64))?)/
      RUST_RAW_IDENT_RE = /\Gr#([A-Za-z_][A-Za-z0-9_]*)/
      RUST_IDENT_RE = /\G[A-Za-z_][A-Za-z0-9_]*/
      RUST_UPPER_CAMEL_RE = /\A[A-Z](?:[A-Za-z0-9_]*[a-z][A-Za-z0-9_]*)?\z/
      RUST_CALL_FOLLOW_RE = /\G[ \t]*(?:\(|::<)/

      # Configurable per-language commands and resource-safety limits, initialized from defaults
      # and environment variables and updated live via `workspace/didChangeConfiguration`.
      class Config
        attr_reader :max_external, :max_rust, :max_ruby, :max_markdown, :idle_seconds

        def initialize(env: ENV, path_probe: nil)
          @env = env
          @path_probe = path_probe
          @enabled = { ruby: true, rust: true, markdown: true }
          @commands = {
            ruby: DEFAULT_COMMANDS[:ruby],
            rust: DEFAULT_COMMANDS[:rust],
            markdown: DEFAULT_COMMANDS[:markdown]
          }
          @max_external = parse_positive_int(env["R2R_LSP_MAX_EXTERNAL"], 3)
          @max_rust = parse_positive_int(env["R2R_LSP_MAX_RUST"], 1)
          @max_ruby = parse_positive_int(env["R2R_LSP_MAX_RUBY"], 1)
          @max_markdown = parse_positive_int(env["R2R_LSP_MAX_MARKDOWN"], 1)
          @idle_seconds = parse_non_negative_num(env["R2R_LSP_IDLE_SECS"], 300)

          ENV_COMMANDS.each do |lang, var|
            next unless env.key?(var) && !env[var].nil?

            apply_env_command(lang, env[var])
          end
        end

        def enabled?(lang)
          !!@enabled[lang.to_sym]
        end

        def command_for(lang)
          lang = lang.to_sym
          return nil unless @enabled[lang]

          cmd = @commands[lang]
          return probe_markdown_command if cmd == :auto

          cmd
        end

        def max_for(lang)
          case lang.to_sym
          when :rust then @max_rust
          when :ruby then @max_ruby
          when :markdown then @max_markdown
          else 1
          end
        end

        # Updates language settings and resource limits from LSP `workspace/didChangeConfiguration`
        # `params["settings"]` (top-level or nested under `"r2r"`). Returns the list of language
        # symbols referenced in the update.
        def apply_configuration(settings)
          return [] unless settings.is_a?(Hash)

          root = fetch_hash(settings, "r2r") || settings
          touched = []

          if (langs = fetch_hash(root, "languages"))
            LANGUAGES.each do |lang|
              entry = fetch_hash(langs, lang.to_s)
              next unless entry

              touched << lang
              apply_language_entry(lang, entry)
            end
          end

          if (limits = fetch_hash(root, "limits"))
            apply_limits(limits)
          end

          touched
        end

        private

        def apply_env_command(lang, raw)
          trimmed = raw.to_s.strip
          if trimmed.empty? || %w[off none].include?(trimmed.downcase)
            @enabled[lang] = false
            @commands[lang] = nil
          elsif trimmed.downcase == "auto"
            @enabled[lang] = true
            @commands[lang] = DEFAULT_COMMANDS[lang]
          else
            argv = split_command(trimmed)
            if argv && !argv.empty?
              @enabled[lang] = true
              @commands[lang] = argv.freeze
            else
              @enabled[lang] = false
              @commands[lang] = nil
            end
          end
        end

        def apply_language_entry(lang, entry)
          has_enabled = has_key?(entry, "enabled")
          has_command = has_key?(entry, "command")

          if has_command
            raw = fetch_key(entry, "command")
            if raw.is_a?(Array)
              argv = raw.map(&:to_s).reject(&:empty?)
              if argv.empty?
                @commands[lang] = DEFAULT_COMMANDS[lang]
              else
                @commands[lang] = argv.freeze
                @enabled[lang] = true unless has_enabled
              end
            else
              trimmed = raw.to_s.strip
              if trimmed.empty? || trimmed.downcase == "auto"
                @commands[lang] = DEFAULT_COMMANDS[lang]
                @enabled[lang] = true unless has_enabled
              elsif %w[off none].include?(trimmed.downcase)
                @commands[lang] = nil
                @enabled[lang] = false
              else
                argv = split_command(trimmed)
                if argv && !argv.empty?
                  @commands[lang] = argv.freeze
                  @enabled[lang] = true unless has_enabled
                end
              end
            end
          end

          return unless has_enabled

          enabled_val = !!fetch_key(entry, "enabled")
          @enabled[lang] = enabled_val
          @commands[lang] = DEFAULT_COMMANDS[lang] if enabled_val && @commands[lang].nil?
        end

        def apply_limits(limits)
          @max_external = parse_positive_int(fetch_key(limits, "max_external"), @max_external) if has_key?(limits, "max_external")
          @max_rust = parse_positive_int(fetch_key(limits, "max_rust"), @max_rust) if has_key?(limits, "max_rust")
          @max_ruby = parse_positive_int(fetch_key(limits, "max_ruby"), @max_ruby) if has_key?(limits, "max_ruby")
          @max_markdown = parse_positive_int(fetch_key(limits, "max_markdown"), @max_markdown) if has_key?(limits, "max_markdown")
          @idle_seconds = parse_non_negative_num(fetch_key(limits, "idle_seconds"), @idle_seconds) if has_key?(limits, "idle_seconds")
        end

        def probe_markdown_command
          MARKDOWN_CANDIDATES.find { |argv| executable_available?(argv.first) }
        end

        def executable_available?(bin)
          return !!@path_probe.call(bin) if @path_probe

          if bin.include?(File::SEPARATOR)
            return File.file?(bin) && File.executable?(bin)
          end

          @env["PATH"].to_s.split(File::PATH_SEPARATOR).any? do |dir|
            next false if dir.empty?

            candidate = File.join(dir, bin)
            File.file?(candidate) && File.executable?(candidate)
          end
        end

        def split_command(str)
          Shellwords.split(str)
        rescue ArgumentError
          nil
        end

        def parse_positive_int(value, fallback)
          return fallback if value.nil? || value.to_s.strip.empty?

          parsed = Integer(value.to_s, 10)
          [parsed, 1].max
        rescue ArgumentError, TypeError
          fallback
        end

        def parse_non_negative_num(value, fallback)
          return fallback if value.nil? || value.to_s.strip.empty?

          parsed = Float(value)
          return 0 if parsed <= 0

          parsed == parsed.to_i ? parsed.to_i : parsed
        rescue ArgumentError, TypeError
          fallback
        end

        def has_key?(hash, str_key)
          hash.key?(str_key) || hash.key?(str_key.to_sym)
        end

        def fetch_key(hash, str_key)
          return hash[str_key] if hash.key?(str_key)

          hash[str_key.to_sym]
        end

        def fetch_hash(hash, str_key)
          val = fetch_key(hash, str_key)
          val.is_a?(Hash) ? val : nil
        end
      end

      module_function

      # Classifies a file URI or path into `:ruby`, `:rust`, `:markdown`, or `nil`.
      # `.rbst` files always return `nil` so they stay exclusively on the dialect/compose path.
      def language_for(uri_or_path)
        return nil if uri_or_path.nil?

        path = Uri.to_path(uri_or_path)
        return nil if path.empty?

        base = File.basename(path)
        ext = File.extname(base).downcase
        return nil if ext == ".rbst"
        return :ruby if RUBY_EXTENSIONS.include?(ext) || RUBY_FILENAMES.include?(base)
        return :rust if ext == ".rs"
        return :markdown if MARKDOWN_EXTENSIONS.include?(ext)

        nil
      end

      # Resolves the project root for an external language server.
      # For `:rust`, returns `nil` if no enclosing `Cargo.toml` is found so `rust-analyzer`
      # is never spawned on a bare non-Cargo folder.
      def root_for(lang, path, workspace_root: nil)
        ws_root = normalize_dir(workspace_root)
        return ws_root if (path.nil? || path.to_s.empty?) && lang.to_sym == :markdown
        return nil if path.nil? || path.to_s.empty?

        file_path = File.expand_path(Uri.to_path(path))
        start_dir = File.directory?(file_path) ? file_path : File.dirname(file_path)
        bound = ws_root && under_root?(start_dir, ws_root) ? ws_root : nil

        case lang.to_sym
        when :rust
          rust_root(start_dir, bound)
        when :ruby
          ruby_root(start_dir, bound) || bound || start_dir
        when :markdown
          bound || start_dir
        else
          nil
        end
      end

      # Remaps LSP delta-encoded semantic token `data` from `child_legend` into `Tokens::TYPES`,
      # preserving exact delta-line and delta-startChar encoding when unmapped tokens are skipped.
      def remap_semantic_tokens(data, child_legend)
        return [] unless data.is_a?(Array) && child_legend.is_a?(Array) && !child_legend.empty?

        abs_line = 0
        abs_char = 0
        prev_out_line = 0
        prev_out_char = 0
        out = []

        data.each_slice(5) do |dl, dc, len, type_idx, _mods|
          break unless dl && dc && len && type_idx

          abs_line += dl
          abs_char = dl.zero? ? abs_char + dc : dc
          next unless len.positive?
          next if type_idx.negative?

          child_type = child_legend[type_idx]
          mapped = TOKEN_TYPE_MAP[child_type]
          next unless mapped

          mapped_idx = Tokens::TYPES.index(mapped)
          next unless mapped_idx

          out_dl = abs_line - prev_out_line
          out_dc = out_dl.zero? ? abs_char - prev_out_char : abs_char
          out.push(out_dl, out_dc, len, mapped_idx, 0)
          prev_out_line = abs_line
          prev_out_char = abs_char
        end

        out
      end

      # Zero-dependency lexical LSP semantic tokens for Rust using `Tokens::TYPES` indices.
      def rust_tokens(text)
        str = text.to_s
        return [] if str.empty?

        unless str.encoding == Encoding::UTF_8 && str.valid_encoding?
          str = str.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
        end

        lines = str.split("\n", -1)
        tokens = []
        block_comment_depth = 0
        raw_string_hashes = nil
        in_string = false
        expect_fn_name = false

        lines.each_with_index do |line, line_idx|
          clean = line.end_with?("\r") ? line.chop : line
          len = clean.length
          next if len.zero?

          ascii = clean.ascii_only?
          pos = 0

          if block_comment_depth.positive?
            pos, block_comment_depth = scan_rust_block_comment(clean, 0, block_comment_depth)
            emit_rust_span(tokens, clean, line_idx, 0, pos, "comment", ascii)
            next if block_comment_depth.positive?
          elsif !raw_string_hashes.nil?
            close_delim = "\"" + ("#" * raw_string_hashes)
            if (close_pos = clean.index(close_delim, 0))
              pos = close_pos + close_delim.length
              emit_rust_span(tokens, clean, line_idx, 0, pos, "string", ascii)
              raw_string_hashes = nil
            else
              emit_rust_span(tokens, clean, line_idx, 0, len, "string", ascii)
              next
            end
          elsif in_string
            pos, in_string = scan_rust_string(clean, 0)
            emit_rust_span(tokens, clean, line_idx, 0, pos, "string", ascii)
            next if in_string
          end

          while pos < len
            ch = clean[pos]

            if ch == " " || ch == "\t"
              pos += 1
              pos += 1 while pos < len && (clean[pos] == " " || clean[pos] == "\t")
              next
            end

            if ch == "/"
              nxt = clean[pos + 1]
              if nxt == "/"
                emit_rust_span(tokens, clean, line_idx, pos, len, "comment", ascii)
                break
              elsif nxt == "*"
                end_pos, block_comment_depth = scan_rust_block_comment(clean, pos + 2, 1)
                emit_rust_span(tokens, clean, line_idx, pos, end_pos, "comment", ascii)
                pos = end_pos
                next
              end
            end

            if (ch == "r" || ch == "b" || ch == "c") && (m = clean.match(RUST_RAW_STRING_OPEN, pos))
              hashes = m[1].length
              close_delim = "\"" + ("#" * hashes)
              scan = m.end(0)
              expect_fn_name = false
              if (close_pos = clean.index(close_delim, scan))
                end_pos = close_pos + close_delim.length
                emit_rust_span(tokens, clean, line_idx, pos, end_pos, "string", ascii)
                pos = end_pos
                next
              else
                emit_rust_span(tokens, clean, line_idx, pos, len, "string", ascii)
                raw_string_hashes = hashes
                break
              end
            end

            if ch == "\"" || ((ch == "b" || ch == "c") && clean[pos + 1] == "\"")
              prefix_len = ch == "\"" ? 1 : 2
              end_pos, in_string = scan_rust_string(clean, pos + prefix_len)
              emit_rust_span(tokens, clean, line_idx, pos, end_pos, "string", ascii)
              expect_fn_name = false
              pos = end_pos
              break if in_string

              next
            end

            if ch == "b" && clean[pos + 1] == "'" && (m = clean.match(RUST_BYTE_CHAR_RE, pos))
              emit_rust_span(tokens, clean, line_idx, pos, m.end(0), "string", ascii)
              expect_fn_name = false
              pos = m.end(0)
              next
            end

            if ch == "'"
              if (m = clean.match(RUST_CHAR_RE, pos))
                emit_rust_span(tokens, clean, line_idx, pos, m.end(0), "string", ascii)
                expect_fn_name = false
                pos = m.end(0)
                next
              elsif (m = clean.match(RUST_LIFETIME_RE, pos))
                emit_rust_span(tokens, clean, line_idx, pos, m.end(0), "variable", ascii)
                expect_fn_name = false
                pos = m.end(0)
                next
              end
            end

            if ch == "#" && (clean[pos + 1] == "[" || (clean[pos + 1] == "!" && clean[pos + 2] == "["))
              m = clean.match(RUST_ATTR_RE, pos)
              emit_rust_span(tokens, clean, line_idx, pos, m.end(0), "symbol", ascii)
              expect_fn_name = false
              pos = m.end(0)
              next
            end

            if ch >= "0" && ch <= "9"
              m = clean.match(RUST_NUMBER_RE, pos)
              emit_rust_span(tokens, clean, line_idx, pos, m.end(0), "number", ascii)
              expect_fn_name = false
              pos = m.end(0)
              next
            end

            if ch == "r" && clean[pos + 1] == "#" && (m = clean.match(RUST_RAW_IDENT_RE, pos))
              ident = m[1]
              end_pos = m.end(0)
              if clean[end_pos] == "!" && clean[end_pos + 1] != "="
                emit_rust_span(tokens, clean, line_idx, pos, end_pos + 1, "function", ascii)
                pos = end_pos + 1
              elsif expect_fn_name
                emit_rust_span(tokens, clean, line_idx, pos, end_pos, "function", ascii)
                pos = end_pos
              elsif ident.match?(RUST_UPPER_CAMEL_RE)
                emit_rust_span(tokens, clean, line_idx, pos, end_pos, "type", ascii)
                pos = end_pos
              elsif clean.match?(RUST_CALL_FOLLOW_RE, end_pos)
                emit_rust_span(tokens, clean, line_idx, pos, end_pos, "function", ascii)
                pos = end_pos
              else
                pos = end_pos
              end
              expect_fn_name = false
              next
            end

            if (ch >= "a" && ch <= "z") || (ch >= "A" && ch <= "Z") || ch == "_"
              m = clean.match(RUST_IDENT_RE, pos)
              ident = m[0]
              end_pos = m.end(0)
              if RUST_KEYWORDS[ident]
                emit_rust_span(tokens, clean, line_idx, pos, end_pos, "keyword", ascii)
                expect_fn_name = (ident == "fn")
                pos = end_pos
              elsif clean[end_pos] == "!" && clean[end_pos + 1] != "="
                emit_rust_span(tokens, clean, line_idx, pos, end_pos + 1, "function", ascii)
                expect_fn_name = false
                pos = end_pos + 1
              elsif expect_fn_name
                emit_rust_span(tokens, clean, line_idx, pos, end_pos, "function", ascii)
                expect_fn_name = false
                pos = end_pos
              elsif RUST_BUILTIN_TYPES[ident] || ident.match?(RUST_UPPER_CAMEL_RE)
                emit_rust_span(tokens, clean, line_idx, pos, end_pos, "type", ascii)
                expect_fn_name = false
                pos = end_pos
              elsif clean.match?(RUST_CALL_FOLLOW_RE, end_pos)
                emit_rust_span(tokens, clean, line_idx, pos, end_pos, "function", ascii)
                expect_fn_name = false
                pos = end_pos
              else
                expect_fn_name = false
                pos = end_pos
              end
              next
            end

            expect_fn_name = false
            pos += 1
          end
        end

        encode_tokens(tokens)
      end

      # Zero-dependency LSP semantic tokens for Markdown using `Tokens::TYPES` indices.
      def markdown_tokens(text)
        lines = text.to_s.split("\n", -1)
        tokens = []
        in_fence = nil
        in_comment = false

        lines.each_with_index do |line, line_idx|
          clean = line.end_with?("\r") ? line.chop : line

          if in_fence
            emit_char_span(tokens, clean, line_idx, 0, clean.length, "string") unless clean.empty?
            fence_char, fence_len = in_fence
            in_fence = nil if closing_fence?(clean, fence_char, fence_len)
            next
          end

          if in_comment
            if (close_pos = clean.index("-->"))
              end_char = close_pos + 3
              emit_char_span(tokens, clean, line_idx, 0, end_char, "comment")
              in_comment = false
              in_comment = scan_markdown_inline(tokens, clean, line_idx, end_char)
            else
              emit_char_span(tokens, clean, line_idx, 0, clean.length, "comment") unless clean.empty?
            end
            next
          end

          if (fence = opening_fence(clean))
            in_fence = fence
            emit_char_span(tokens, clean, line_idx, 0, clean.length, "string")
            next
          end

          if (m = clean.match(/\A( {0,3})(\#{1,6})(?:[ \t]+.*|[ \t]*)\z/))
            emit_char_span(tokens, clean, line_idx, m.begin(2), clean.length, "keyword")
            next
          end

          in_comment = scan_markdown_inline(tokens, clean, line_idx, 0)
        end

        encode_tokens(tokens)
      end

      # Zero-dependency LSP `SymbolInformation` outline for Markdown ATX headings (skipping
      # fenced code blocks and multi-line HTML comments).
      def markdown_symbols(text, uri)
        lines = text.to_s.split("\n", -1)
        headings = []
        in_fence = nil
        in_comment = false

        lines.each_with_index do |line, line_idx|
          clean = line.end_with?("\r") ? line.chop : line

          if in_fence
            fence_char, fence_len = in_fence
            in_fence = nil if closing_fence?(clean, fence_char, fence_len)
            next
          end

          if in_comment
            in_comment = false if clean.include?("-->")
            next
          end

          if (fence = opening_fence(clean))
            in_fence = fence
            next
          end

          if clean.include?("<!--") && !clean.include?("-->")
            in_comment = true
            next
          end

          next unless (m = clean.match(/\A {0,3}(\#{1,6})(?:[ \t]+(.*?))?[ \t]*\z/))

          level = m[1].length
          raw_title = m[2].to_s.sub(/[ \t]+#+[ \t]*\z/, "").strip
          next if raw_title.empty?

          end_utf16 = Position.to_lsp(clean, clean.bytesize + 1)
          headings << { level: level, name: raw_title, line: line_idx, end_char: end_utf16, has_children: false }
        end

        stack = []
        headings.each do |h|
          stack.pop while stack.last && stack.last[:level] >= h[:level]
          if (parent = stack.last)
            parent[:has_children] = true
            h[:container] = stack.map { |entry| entry[:name] }.join("/")
          else
            h[:container] = ""
          end
          stack.push(h)
        end

        headings.map do |h|
          {
            name: h[:name],
            kind: h[:has_children] ? 3 : 15,
            containerName: h[:container],
            location: {
              uri: uri,
              range: {
                start: { line: h[:line], character: 0 },
                end: { line: h[:line], character: h[:end_char] }
              }
            }
          }
        end
      end

      # -- internal helpers -------------------------------------------------------------------------

      def normalize_dir(dir)
        return nil if dir.nil? || dir.to_s.empty?

        File.expand_path(Uri.to_path(dir))
      end

      def under_root?(dir, bound)
        return true unless bound
        return true if bound == File::SEPARATOR

        dir == bound || dir.start_with?("#{bound}#{File::SEPARATOR}")
      end

      def walk_ancestors(start_dir, bound)
        cur = start_dir
        loop do
          yield cur
          break if bound && cur == bound

          parent = File.dirname(cur)
          break if parent == cur

          cur = parent
        end
      end

      def rust_root(start_dir, bound)
        nearest = nil
        outermost_workspace = nil

        walk_ancestors(start_dir, bound) do |dir|
          cargo = File.join(dir, "Cargo.toml")
          next unless File.file?(cargo)

          nearest ||= dir
          content = begin
            File.read(cargo, encoding: "UTF-8")
          rescue SystemCallError
            ""
          end
          outermost_workspace = dir if content.match?(/^\s*\[workspace\]\s*(?:#.*)?$/)
        end

        outermost_workspace || nearest
      end

      def ruby_root(start_dir, bound)
        walk_ancestors(start_dir, bound) do |dir|
          return dir if File.file?(File.join(dir, "Gemfile"))

          has_gemspec = begin
            File.directory?(dir) && Dir.children(dir).any? do |entry|
              entry.end_with?(".gemspec") && File.file?(File.join(dir, entry))
            end
          rescue SystemCallError
            false
          end
          return dir if has_gemspec
        end
        nil
      end

      def opening_fence(line)
        m = line.match(/\A {0,3}(`{3,}|~{3,})/)
        return nil unless m

        fence = m[1]
        # Backtick info strings cannot contain backticks in CommonMark
        return nil if fence.start_with?("`") && line.slice(m.end(1)..).to_s.include?("`")

        [fence[0], fence.length]
      end

      def closing_fence?(line, fence_char, fence_len)
        m = line.match(/\A {0,3}(#{Regexp.escape(fence_char)}{#{fence_len},})[ \t]*\z/)
        !m.nil?
      end

      def scan_markdown_inline(tokens, line, line_idx, pos)
        len = line.length
        while pos < len
          m = line.match(/<!--|`+|\[[^\]]*\]\(([^)\s]+)(?:\s+[^)]*)?\)/, pos)
          break unless m

          match_start = m.begin(0)
          match_text = m[0]

          if match_text == "<!--"
            if (close_pos = line.index("-->", match_start + 4))
              end_char = close_pos + 3
              emit_char_span(tokens, line, line_idx, match_start, end_char, "comment")
              pos = end_char
            else
              emit_char_span(tokens, line, line_idx, match_start, len, "comment")
              return true
            end
          elsif match_text.start_with?("`")
            ticks = match_text
            if (close_pos = line.index(ticks, match_start + ticks.length))
              end_char = close_pos + ticks.length
              emit_char_span(tokens, line, line_idx, match_start, end_char, "string")
              pos = end_char
            else
              pos = match_start + ticks.length
            end
          else
            # Link [label](url) -> highlight url as "symbol"
            emit_char_span(tokens, line, line_idx, m.begin(1), m.end(1), "symbol")
            pos = m.end(0)
          end
        end
        false
      end

      def scan_rust_block_comment(line, scan, depth)
        len = line.length
        while depth.positive?
          hit = line.index(%r{/\*|\*/}, scan)
          unless hit
            scan = len
            break
          end
          depth += line.slice(hit, 2) == "/*" ? 1 : -1
          scan = hit + 2
        end
        [scan, depth]
      end

      def scan_rust_string(line, scan)
        len = line.length
        while scan < len
          hit = line.index(/["\\]/, scan)
          return [len, true] unless hit

          if line[hit] == "\\"
            scan = hit + 2
          else
            return [hit + 1, false]
          end
        end
        [len, true]
      end

      def emit_rust_span(tokens, line, line_idx, start_char, stop_char, kind, ascii)
        return unless stop_char > start_char

        if ascii
          tokens << [line_idx, start_char, stop_char - start_char, kind]
        else
          emit_char_span(tokens, line, line_idx, start_char, stop_char, kind)
        end
      end

      def emit_char_span(tokens, line, line_idx, start_char, stop_char, kind)
        return unless stop_char > start_char

        start_byte = line.slice(0, start_char).to_s.bytesize
        stop_byte = line.slice(0, stop_char).to_s.bytesize
        from = Position.to_lsp(line, start_byte + 1)
        length = Position.to_lsp(line, stop_byte + 1) - from
        tokens << [line_idx, from, length, kind] if length.positive?
      end

      def encode_tokens(tokens)
        line = 0
        char = 0
        tokens.flat_map do |l, c, length, kind|
          delta = [l - line, l == line ? c - char : c, length, Tokens::TYPES.index(kind), 0]
          line = l
          char = c
          delta
        end
      end

      private_class_method :normalize_dir, :under_root?, :walk_ancestors, :rust_root, :ruby_root,
                           :opening_fence, :closing_fence?, :scan_markdown_inline,
                           :scan_rust_block_comment, :scan_rust_string, :emit_rust_span,
                           :emit_char_span, :encode_tokens
    end
  end
end
