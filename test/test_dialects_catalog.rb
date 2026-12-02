# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"
require "r2r_core"

class TestDialectsCatalog < Minitest::Test
  D = R2rCore::Dialects
  C = R2rCore::Dialects::Catalog

  def setup
    @saved_reg = D.instance_variable_get(:@registry).dup
    @saved_lsp = D.instance_variable_get(:@lsp).dup
    @saved_lsp_domain = D.instance_variable_get(:@lsp_domain).dup
    D.instance_variable_get(:@registry).clear
    D.instance_variable_get(:@lsp).clear
    D.instance_variable_get(:@lsp_domain).clear
  end

  def teardown
    D.instance_variable_set(:@registry, @saved_reg)
    D.instance_variable_set(:@lsp, @saved_lsp)
    D.instance_variable_set(:@lsp_domain, @saved_lsp_domain)
  end

  def test_catalog_maps_roots_domains_and_names
    assert_equal "axum_dsl", C.for_root(:server).gem
    assert_equal "axum_dsl", C.for_root(:model).gem
    assert_equal "clap_dsl", C.for_domain(:cli).gem
    assert_equal "rmcp_dsl", C.for_name("mcp").gem
    assert_equal "gpui_dsl", C.for_name("gpui_dsl").gem
    assert_equal "jiff_dsl", C.for_root(:temporal).gem
    assert_equal "jiff_dsl", C.for_domain(:temporal).gem
    assert_equal "jiff_dsl", C.for_name("jiff_dsl").gem
    assert_equal "jiff_dsl", C.for_name("temporal").gem
    assert_nil C.for_root(:unknown_kw)
  end

  def test_missing_dialect_reports_uninstalled_known_dsl_and_ignores_loaded_or_unknown
    miss = D.missing_dialect("server \"app\" do\nend\n")
    assert_equal({ gem: "axum_dsl", domain: :web, root: :server }, miss)
    assert_includes D.no_dsl("server \"app\" do\nend\n"), "r2r install axum_dsl"

    frag_miss = D.missing_dialect("fragment dsl: :web do\nend\n")
    assert_equal({ gem: "axum_dsl", domain: :web, root: :fragment }, frag_miss)

    assert_nil D.missing_dialect("nobody \"x\"\n")

    D.register_lsp(roots: :server, command: %w[axum lsp], domain: :web)
    assert_nil D.missing_dialect("server \"app\" do\nend\n")
    assert_nil D.missing_dialect("fragment dsl: :web do\nend\n")

    D.instance_variable_get(:@lsp).clear
    D.instance_variable_get(:@lsp_domain).clear
    entry = D::Entry.new(fn: "run", async: true, attribute: nil, serves: true)
    D.register(root: :server, name: "axum", domain: :web, build: ->(*, **) { true }, entry: entry)
    assert_nil D.missing_dialect("server \"app\" do\nend\n")
    assert_nil D.missing_dialect("fragment dsl: :web do\nend\n")
  end

  def test_scan_project_infers_needed_dialects_from_rbst_and_compose
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "sub"))
      FileUtils.mkdir_p(File.join(dir, "target"))
      File.write(File.join(dir, "cli.rbst"), "cli \"demo\", version: \"0.1.0\" do\nend\n")
      File.write(File.join(dir, "sub/frag.rbst"), "fragment dsl: :ui do\nend\n")
      File.write(File.join(dir, "compose.rbst"), <<~RB)
        compose :app do
          part :daemon, dsl: :mcp
          part :cli, dsl: :cli
          output :binary do
            serve :daemon
          end
        end
      RB
      File.write(File.join(dir, "target/ignored.rbst"), "server \"skip\" do\nend\n")

      found = C.scan_project(dir)
      gems = found.keys.map(&:gem).sort
      assert_equal %w[clap_dsl gpui_dsl rmcp_dsl], gems
      assert_equal ["cli.rbst", "compose.rbst"], found[C.for_name("clap_dsl")][:files]
      refute found[C.for_name("clap_dsl")][:loaded]
    end
  end

  def test_jiff_dsl_missing_dialect_and_scan_project
    miss = D.missing_dialect("temporal \"sched\" do\nend\n")
    assert_equal({ gem: "jiff_dsl", domain: :temporal, root: :temporal }, miss)
    assert_includes D.no_dsl("temporal \"sched\" do\nend\n"), "r2r install jiff_dsl"

    frag_miss = D.missing_dialect("fragment dsl: :temporal do\nend\n")
    assert_equal({ gem: "jiff_dsl", domain: :temporal, root: :fragment }, frag_miss)

    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "parts"))
      File.write(File.join(dir, "sched.rbst"), "temporal \"sched\" do\nend\n")
      File.write(File.join(dir, "parts/cal.rbst"), "fragment dsl: :temporal do\nend\n")

      found = C.scan_project(dir)
      entry = C.for_name("jiff_dsl")
      assert_equal ["jiff_dsl"], found.keys.map(&:gem)
      assert_equal ["parts/cal.rbst", "sched.rbst"], found[entry][:files]
      refute found[entry][:loaded]
    end
  end
end
