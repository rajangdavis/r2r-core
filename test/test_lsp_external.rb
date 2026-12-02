# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"
require "r2r_core"

class TestLspExternal < Minitest::Test
  Ext = R2rCore::Lsp::External
  TYPES = R2rCore::Lsp::Tokens::TYPES

  def test_language_for_classifies_ruby_rust_markdown_and_excludes_rbst
    assert_nil Ext.language_for(nil)
    assert_nil Ext.language_for("")
    assert_nil Ext.language_for("file:///work/app.rbst")
    assert_nil Ext.language_for("/work/app.rbst")
    assert_nil Ext.language_for("file:///work/notes.txt")

    assert_equal :ruby, Ext.language_for("file:///work/foo.rb")
    assert_equal :ruby, Ext.language_for("/work/tasks/build.rake")
    assert_equal :ruby, Ext.language_for("file:///work/my_gem.gemspec")
    assert_equal :ruby, Ext.language_for("file:///work/Rakefile")
    assert_equal :ruby, Ext.language_for("file:///work/Gemfile")
    assert_equal :ruby, Ext.language_for("file:///work/Guardfile")

    assert_equal :rust, Ext.language_for("file:///work/src/main.rs")
    assert_equal :rust, Ext.language_for("/work/lib.rs")

    assert_equal :markdown, Ext.language_for("file:///work/README.md")
    assert_equal :markdown, Ext.language_for("/work/docs/guide.markdown")
  end

  def test_root_for_rust_guard_nearest_and_workspace
    Dir.mktmpdir do |tmp|
      # 1. Bare folder with NO Cargo.toml -> MUST return nil
      bare = File.join(tmp, "bare")
      FileUtils.mkdir_p(bare)
      bare_rs = File.join(bare, "scratch.rs")
      File.write(bare_rs, "fn main() {}\n")
      assert_nil Ext.root_for(:rust, bare_rs, workspace_root: tmp)
      assert_nil Ext.root_for(:rust, "file://#{bare_rs}", workspace_root: tmp)

      # 2. Monorepo without root Cargo.toml -> resolves to nearest enclosing Cargo.toml
      mono = File.join(tmp, "mono")
      crate_src = File.join(mono, "raj-daemon", "rust")
      FileUtils.mkdir_p(crate_src)
      File.write(File.join(mono, "raj-daemon", "Cargo.toml"), "[package]\nname = \"raj-daemon\"\n")
      main_rs = File.join(crate_src, "main.rs")
      File.write(main_rs, "fn main() {}\n")
      assert_equal File.join(mono, "raj-daemon"), Ext.root_for(:rust, main_rs, workspace_root: mono)

      # 3. Nested Cargo workspace -> prefers outermost [workspace] Cargo.toml inside workspace_root
      ws = File.join(mono, "ws")
      member_src = File.join(ws, "crates", "core", "src")
      FileUtils.mkdir_p(member_src)
      File.write(File.join(ws, "Cargo.toml"), "[workspace]\nmembers = [\"crates/core\"]\n")
      File.write(File.join(ws, "crates", "core", "Cargo.toml"), "[package]\nname = \"core\"\n")
      lib_rs = File.join(member_src, "lib.rs")
      File.write(lib_rs, "pub fn hi() {}\n")
      assert_equal ws, Ext.root_for(:rust, lib_rs, workspace_root: mono)
    end
  end

  def test_root_for_ruby_and_markdown
    Dir.mktmpdir do |tmp|
      gem_dir = File.join(tmp, "my_gem")
      lib_dir = File.join(gem_dir, "lib")
      FileUtils.mkdir_p(lib_dir)
      File.write(File.join(gem_dir, "my_gem.gemspec"), "# spec\n")
      rb_file = File.join(lib_dir, "my_gem.rb")
      File.write(rb_file, "module MyGem; end\n")
      assert_equal gem_dir, Ext.root_for(:ruby, rb_file, workspace_root: tmp)

      app_dir = File.join(tmp, "app")
      FileUtils.mkdir_p(File.join(app_dir, "src"))
      File.write(File.join(app_dir, "Gemfile"), "source 'https://rubygems.org'\n")
      app_rb = File.join(app_dir, "src", "run.rb")
      File.write(app_rb, "puts 1\n")
      assert_equal app_dir, Ext.root_for(:ruby, app_rb, workspace_root: tmp)

      loose_dir = File.join(tmp, "loose")
      FileUtils.mkdir_p(loose_dir)
      loose_rb = File.join(loose_dir, "x.rb")
      assert_equal tmp, Ext.root_for(:ruby, loose_rb, workspace_root: tmp)
      assert_equal loose_dir, Ext.root_for(:ruby, loose_rb, workspace_root: nil)

      md_file = File.join(loose_dir, "README.md")
      assert_equal tmp, Ext.root_for(:markdown, md_file, workspace_root: tmp)
      assert_equal loose_dir, Ext.root_for(:markdown, md_file, workspace_root: nil)
    end
  end

  def test_config_defaults_env_overrides_and_markdown_probe_order
    # Defaults with empty env and no markdown server on PATH
    cfg = Ext::Config.new(env: {}, path_probe: ->(_) { false })
    assert cfg.enabled?(:ruby)
    assert cfg.enabled?(:rust)
    assert cfg.enabled?(:markdown)
    assert_equal ["ruby-lsp"], cfg.command_for(:ruby)
    assert_equal ["rust-analyzer"], cfg.command_for(:rust)
    assert_nil cfg.command_for(:markdown)
    assert_equal 3, cfg.max_external
    assert_equal 1, cfg.max_rust
    assert_equal 1, cfg.max_ruby
    assert_equal 1, cfg.max_markdown
    assert_equal 300, cfg.idle_seconds

    # Markdown probe order: remark-language-server > marksman > markdown-oxide
    cfg_all = Ext::Config.new(env: {}, path_probe: ->(bin) { %w[remark-language-server marksman markdown-oxide].include?(bin) })
    assert_equal ["remark-language-server", "--stdio"], cfg_all.command_for(:markdown)

    cfg_marksman = Ext::Config.new(env: {}, path_probe: ->(bin) { %w[marksman markdown-oxide].include?(bin) })
    assert_equal ["marksman", "server"], cfg_marksman.command_for(:markdown)

    cfg_oxide = Ext::Config.new(env: {}, path_probe: ->(bin) { bin == "markdown-oxide" })
    assert_equal ["markdown-oxide"], cfg_oxide.command_for(:markdown)

    # Env overrides, "off" disabling, and clamping
    env = {
      "R2R_LSP_RUBY" => "bundle exec ruby-lsp",
      "R2R_LSP_RUST" => "off",
      "R2R_LSP_MARKDOWN" => "",
      "R2R_LSP_MAX_EXTERNAL" => "5",
      "R2R_LSP_MAX_RUST" => "0",
      "R2R_LSP_MAX_RUBY" => "-2",
      "R2R_LSP_MAX_MARKDOWN" => "2",
      "R2R_LSP_IDLE_SECS" => "0"
    }
    cfg_env = Ext::Config.new(env: env, path_probe: ->(_) { true })
    assert cfg_env.enabled?(:ruby)
    assert_equal %w[bundle exec ruby-lsp], cfg_env.command_for(:ruby)
    refute cfg_env.enabled?(:rust)
    assert_nil cfg_env.command_for(:rust)
    refute cfg_env.enabled?(:markdown)
    assert_nil cfg_env.command_for(:markdown)
    assert_equal 5, cfg_env.max_external
    assert_equal 1, cfg_env.max_rust
    assert_equal 1, cfg_env.max_ruby
    assert_equal 2, cfg_env.max_markdown
    assert_equal 0, cfg_env.idle_seconds
  end

  def test_config_apply_configuration_top_level_and_nested_r2r
    cfg = Ext::Config.new(env: {}, path_probe: ->(bin) { bin == "remark-language-server" })
    touched = cfg.apply_configuration({
      "r2r" => {
        "languages" => {
          "ruby" => { "enabled" => false },
          "rust" => { "command" => "/opt/bin/rust-analyzer --log-file /tmp/ra.log" },
          "markdown" => { "command" => "off" }
        },
        "limits" => {
          "max_external" => 4,
          "max_rust" => 2,
          "idle_seconds" => 60
        }
      }
    })
    assert_equal %i[ruby rust markdown], touched
    refute cfg.enabled?(:ruby)
    assert_nil cfg.command_for(:ruby)
    assert cfg.enabled?(:rust)
    assert_equal ["/opt/bin/rust-analyzer", "--log-file", "/tmp/ra.log"], cfg.command_for(:rust)
    refute cfg.enabled?(:markdown)
    assert_equal 4, cfg.max_external
    assert_equal 2, cfg.max_rust
    assert_equal 60, cfg.idle_seconds

    # Reset via "" / "auto" at top-level
    cfg.apply_configuration({
      "languages" => {
        "rust" => { "command" => "" },
        "markdown" => { "command" => "auto" }
      }
    })
    assert_equal ["rust-analyzer"], cfg.command_for(:rust)
    assert cfg.enabled?(:markdown)
    assert_equal ["remark-language-server", "--stdio"], cfg.command_for(:markdown)
  end

  def test_remap_semantic_tokens_preserves_deltas_when_skipping_unmapped
    legend = %w[unmappedStart keyword unmappedMid struct lifetime macro field comment]
    # Tokens:
    # Line 0, col 0, len 2 -> unmappedStart (0) [SKIPPED]
    # Line 0, col 3, len 2 -> keyword (1)       [KEPT: dl=0, dc=3]
    # Line 0, col 7, len 4 -> unmappedMid (2)   [SKIPPED]
    # Line 0, col 13, len 5 -> struct (3)       [KEPT: dl=0, dc=10]
    # Line 2, col 1, len 3 -> unmappedMid (2)   [SKIPPED]
    # Line 2, col 6, len 2 -> lifetime (4)      [KEPT: dl=2, dc=6]
    # Line 2, col 10, len 4 -> macro (5)        [KEPT: dl=0, dc=4]
    # Line 3, col 0, len 5 -> field (6)         [KEPT: dl=1, dc=0]
    raw = [
      0, 0, 2, 0, 0,
      0, 3, 2, 1, 0,
      0, 4, 4, 2, 0,
      0, 6, 5, 3, 0,
      2, 1, 3, 2, 0,
      0, 5, 2, 4, 0,
      0, 4, 4, 5, 0,
      1, 0, 5, 6, 0
    ]

    remapped = Ext.remap_semantic_tokens(raw, legend)
    expected = [
      0, 3, 2, TYPES.index("keyword"), 0,
      0, 10, 5, TYPES.index("type"), 0,
      2, 6, 2, TYPES.index("variable"), 0,
      0, 4, 4, TYPES.index("function"), 0,
      1, 0, 5, TYPES.index("property"), 0
    ]
    assert_equal expected, remapped
  end

  def test_markdown_tokens_covers_headings_fences_inline_code_links_comments_and_utf16
    md = <<~MD
      # Title
      See `code` and [docs](https://example.com) <!-- note -->
      ```ruby
      # not a heading
      x = 1
      ```
      é `x` 🚀 [u](https://x)
    MD

    data = Ext.markdown_tokens(md)
    decoded = []
    line = 0
    char = 0
    data.each_slice(5) do |dl, dc, len, type_idx, _|
      line += dl
      char = dl.zero? ? char + dc : dc
      decoded << [line, char, len, TYPES[type_idx]]
    end

    assert_equal [
      [0, 0, 7, "keyword"],          # # Title
      [1, 4, 6, "string"],           # `code`
      [1, 22, 19, "symbol"],         # https://example.com
      [1, 43, 13, "comment"],        # <!-- note -->
      [2, 0, 7, "string"],           # ```ruby
      [3, 0, 15, "string"],          # # not a heading (inside fence!)
      [4, 0, 5, "string"],           # x = 1
      [5, 0, 3, "string"],           # ```
      [6, 2, 3, "string"],           # `x` after "é " (2 UTF-16 units)
      [6, 13, 9, "symbol"]           # https://x after "é `x` 🚀 [u](" (1+1+3+1+2+1+4 = 13 UTF-16 units)
    ], decoded
  end

  def test_markdown_symbols_builds_hierarchy_and_skips_fenced_headings
    md = <<~MD
      # Guide
      Intro text
      ## Setup
      ```bash
      # comment inside fence
      echo hi
      ```
      ### Linux
      ## Usage
    MD

    syms = Ext.markdown_symbols(md, "file:///work/README.md")
    assert_equal [
      ["Guide", 3, "", 0],
      ["Setup", 3, "Guide", 2],
      ["Linux", 15, "Guide/Setup", 7],
      ["Usage", 15, "Guide", 8]
    ], syms.map { |s| [s[:name], s[:kind], s[:containerName], s.dig(:location, :range, :start, :line)] }
    assert_equal "file:///work/README.md", syms.first.dig(:location, :uri)
  end

  def decode_tokens(data)
    decoded = []
    line = 0
    char = 0
    data.each_slice(5) do |dl, dc, len, type_idx, _|
      line += dl
      char = dl.zero? ? char + dc : dc
      decoded << [line, char, len, TYPES[type_idx]]
    end
    decoded
  end

  def test_token_type_map_includes_extended_rust_analyzer_types
    expected = {
      "trait" => "type",
      "builtinAttribute" => "symbol",
      "character" => "string",
      "char" => "string",
      "macroBang" => "function",
      "unresolvedReference" => "variable"
    }
    expected.each do |ra_type, mapped|
      assert_equal mapped, Ext::TOKEN_TYPE_MAP[ra_type], "expected #{ra_type} => #{mapped}"
    end

    legend = expected.keys
    raw = legend.each_index.flat_map { |i| [i.zero? ? 0 : 1, 0, 3, i, 0] }
    decoded = decode_tokens(Ext.remap_semantic_tokens(raw, legend))
    assert_equal expected.values, decoded.map(&:last)
  end

  def test_rust_tokens_empty_and_whitespace
    assert_equal [], Ext.rust_tokens("")
    assert_equal [], Ext.rust_tokens(nil)
    assert_equal [], Ext.rust_tokens("   \n\t\r\n")
  end

  def test_rust_tokens_comments_line_and_nested_multiline_block
    rs = <<~RUST
      // line comment
      /// doc comment
      //! inner doc
      /* outer /* inner */ still */ let x = 1;
      /* multiline
      /* nested

      inner close */
      outer close */ fn done() {}
      /*/
      not self-closed */ let y = 2;
    RUST

    decoded = decode_tokens(Ext.rust_tokens(rs))
    assert_equal [
      [0, 0, 15, "comment"],
      [1, 0, 15, "comment"],
      [2, 0, 13, "comment"],
      [3, 0, 29, "comment"],
      [3, 30, 3, "keyword"],
      [3, 38, 1, "number"],
      [4, 0, 12, "comment"],
      [5, 0, 9, "comment"],
      [7, 0, 14, "comment"],
      [8, 0, 14, "comment"],
      [8, 15, 2, "keyword"],
      [8, 18, 4, "function"],
      [9, 0, 3, "comment"],
      [10, 0, 18, "comment"],
      [10, 19, 3, "keyword"],
      [10, 27, 1, "number"]
    ], decoded
  end

  def test_rust_tokens_strings_raw_escaped_byte_c_and_multiline
    rs = <<~'RUST'
      let a = "hi \"there\" \\";
      let b = b"bytes";
      let c = c"cstr";
      let r1 = r"raw\";
      let r2 = r#"a "quoted" b"#;
      let r3 = br#"raw bytes"#;
      let r4 = cr#"raw c"#;
      let m1 = "line 1
      line 2";
      let m2 = r#"raw 1
      "inner"
      raw 3"#;
    RUST

    decoded = decode_tokens(Ext.rust_tokens(rs))
    strings = decoded.select { |_, _, _, kind| kind == "string" }
    assert_equal [
      [0, 8, 17, "string"],   # "hi \"there\" \\"
      [1, 8, 8, "string"],    # b"bytes"
      [2, 8, 7, "string"],    # c"cstr"
      [3, 9, 7, "string"],    # r"raw\"
      [4, 9, 17, "string"],   # r#"a "quoted" b"#
      [5, 9, 15, "string"],   # br#"raw bytes"#
      [6, 9, 11, "string"],   # cr#"raw c"#
      [7, 9, 7, "string"],    # "line 1
      [8, 0, 7, "string"],    # line 2"
      [9, 9, 8, "string"],    # r#"raw 1
      [10, 0, 7, "string"],   # "inner"
      [11, 0, 7, "string"]    # raw 3"#
    ], strings
  end

  def test_rust_tokens_chars_vs_lifetimes
    rs = <<~'RUST'
      fn pick<'a, 'buf>(x: &'a str, y: &'static str) -> &'buf str {
          let c1 = 'a';
          let c2 = '\n';
          let c3 = '\'';
          let c4 = '\x7f';
          let c5 = '\u{1f600}';
          let b1 = b'x';
          let _u: &'_ str = x;
      }
    RUST

    decoded = decode_tokens(Ext.rust_tokens(rs))
    lifetimes = decoded.select { |_, _, _, kind| kind == "variable" }
    chars = decoded.select { |_, _, _, kind| kind == "string" }

    assert_equal [
      [0, 8, 2, "variable"],   # 'a
      [0, 12, 4, "variable"],  # 'buf
      [0, 22, 2, "variable"],  # 'a
      [0, 34, 7, "variable"],  # 'static
      [0, 51, 4, "variable"],  # 'buf
      [7, 13, 2, "variable"]   # '_
    ], lifetimes

    assert_equal [
      [1, 13, 3, "string"],    # 'a'
      [2, 13, 4, "string"],    # '\n'
      [3, 13, 4, "string"],    # '\''
      [4, 13, 6, "string"],    # '\x7f'
      [5, 13, 11, "string"],   # '\u{1f600}'
      [6, 13, 4, "string"]     # b'x'
    ], chars
  end

  def test_rust_tokens_numbers_attributes_keywords_types_macros_and_functions
    rs = <<~RUST
      #![allow(unused)]
      #[derive(Debug, Clone)]
      #[tokio::main]
      pub struct Foo(usize, f64);
      const MAX_LEN: u64 = 0xff_u32 + 0b1010_u8 + 0o755 + 3.14_f64 + 1.5e-3f32;
      impl Foo {
          pub async fn build<T>(n: i32) -> Self {
              let v = vec![0..10, 42.to_string()];
              let ok = n!=0 && r#type != 1;
              let map = HashMap::<String, Option<bool>>::new();
              println!("done {}", v.len());
              Self(n as usize, 1.0)
          }
      }
    RUST

    decoded = decode_tokens(Ext.rust_tokens(rs))
    lines = rs.split("\n")
    labeled = decoded.map { |l, c, len, kind| [lines[l][c, len], kind] }

    assert_includes labeled, ["#![allow", "symbol"]
    assert_includes labeled, ["#[derive", "symbol"]
    assert_includes labeled, ["Debug", "type"]
    assert_includes labeled, ["Clone", "type"]
    assert_includes labeled, ["#[tokio::main]", "symbol"]
    assert_includes labeled, ["pub", "keyword"]
    assert_includes labeled, ["struct", "keyword"]
    assert_includes labeled, ["Foo", "type"]
    assert_includes labeled, ["usize", "type"]
    assert_includes labeled, ["f64", "type"]
    assert_includes labeled, ["u64", "type"]
    assert_includes labeled, ["0xff_u32", "number"]
    assert_includes labeled, ["0b1010_u8", "number"]
    assert_includes labeled, ["0o755", "number"]
    assert_includes labeled, ["3.14_f64", "number"]
    assert_includes labeled, ["1.5e-3f32", "number"]
    assert_includes labeled, ["async", "keyword"]
    assert_includes labeled, ["fn", "keyword"]
    assert_includes labeled, ["build", "function"]
    assert_includes labeled, ["T", "type"]
    assert_includes labeled, ["Self", "type"]
    assert_includes labeled, ["vec!", "function"]
    assert_includes labeled, ["0", "number"]
    assert_includes labeled, ["10", "number"]
    assert_includes labeled, ["42", "number"]
    assert_includes labeled, ["to_string", "function"]
    assert_includes labeled, ["HashMap", "type"]
    assert_includes labeled, ["String", "type"]
    assert_includes labeled, ["Option", "type"]
    assert_includes labeled, ["bool", "type"]
    assert_includes labeled, ["new", "function"]
    assert_includes labeled, ["println!", "function"]
    assert_includes labeled, ["len", "function"]

    # SCREAMING_SNAKE_CASE constants and raw identifier r#type are not misclassified
    refute labeled.any? { |tok, _| tok == "MAX_LEN" }
    refute labeled.any? { |tok, kind| tok == "type" && kind == "keyword" }
    refute labeled.any? { |tok, kind| tok == "n!" && kind == "function" }
  end

  def test_rust_tokens_utf16_offsets_and_monotonic_non_overlapping
    rs = "let s = \"é\u{1F600}\"; let c = '\u{1F600}'; // café 🚀\n"
    decoded = decode_tokens(Ext.rust_tokens(rs))

    # "let s = " => 8 UTF-16 units
    # "\"é😀\"" => 1 + 1 + 2 + 1 = 5 UTF-16 units (ends at 13)
    # "; " => 2 units (15), "let" => 3 units at 15
    # " c = " => 5 units (23), "'😀'" => 1 + 2 + 1 = 4 UTF-16 units at 23 (ends at 27)
    # "; " => 2 units (29), "// café 🚀" => 10 UTF-16 units at 29
    assert_equal [
      [0, 0, 3, "keyword"],
      [0, 8, 5, "string"],
      [0, 15, 3, "keyword"],
      [0, 23, 4, "string"],
      [0, 29, 10, "comment"]
    ], decoded

    # Verify strict non-decreasing non-overlapping invariant across lines
    prev_line = -1
    prev_end = 0
    decoded.each do |l, c, len, _|
      assert_operator len, :>, 0
      if l == prev_line
        assert_operator c, :>=, prev_end
      else
        assert_operator l, :>, prev_line
      end
      prev_line = l
      prev_end = c + len
    end
  end
end
