# frozen_string_literal: true

require "minitest/autorun"
require "r2r_core"

# The kernel-written `main`: one entry calls into the dialect's part and returns its exit code to the process.
class TestMainFn < Minitest::Test
  E = R2rCore::Dialects::Entry

  def test_a_sync_entry
    assert_equal ["fn main() -> std::process::ExitCode {", "    run()", "}"],
                 R2rCore::MainFn.lines([E.new(fn: "run", async: false, attribute: nil)])
  end

  def test_an_async_entry_carries_its_runtime_attribute
    assert_equal ["#[tokio::main]", "async fn main() -> std::process::ExitCode {", "    run().await", "}"],
                 R2rCore::MainFn.lines([E.new(fn: "run", async: true, attribute: "#[tokio::main]")])
  end

  def test_no_entry_is_refused
    assert_raises(R2rCore::MainFn::Error) { R2rCore::MainFn.lines([]) }
  end

  def test_several_entries_are_not_built_yet
    e = E.new(fn: "run", async: false, attribute: nil)
    err = assert_raises(R2rCore::MainFn::Error) { R2rCore::MainFn.lines([e, e]) }
    assert_includes err.message, "not built yet"
  end

  SERVER = E.new(fn: "run", async: true, attribute: "#[tokio::main]", serves: true)
  COMMAND = E.new(fn: "run", async: false, attribute: nil, from: "run_from")

  def test_a_binary_serves_on_the_first_argument_and_otherwise_runs_the_entry_part
    lines = R2rCore::MainFn.binary_lines(serves: [["daemon", SERVER]], entry: ["cli", COMMAND], program: "app")
    assert_equal ["fn main() -> std::process::ExitCode {",
                  "    let args: Vec<std::ffi::OsString> = std::env::args_os().collect();",
                  "    let word = |i: usize| args.get(i).and_then(|a| a.to_str());",
                  "    if word(1) == Some(\"serve\") {",
                  "        let runtime = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {",
                  "            Ok(runtime) => runtime,",
                  "            Err(e) => {",
                  "                eprintln!(\"cannot start the async runtime: {e}\");",
                  "                return std::process::ExitCode::FAILURE;",
                  "            }",
                  "        };",
                  "        return match word(2) {",
                  "            None if args.len() == 2 => runtime.block_on(daemon::run()),",
                  "            Some(\"daemon\") => runtime.block_on(daemon::run()),",
                  "            _ => {",
                  "                eprintln!(\"usage: app serve\");",
                  "                std::process::ExitCode::from(2)",
                  "            }",
                  "        };",
                  "    }",
                  "    cli::run()",
                  "}"], lines
  end

  def test_no_served_part_means_no_serve_command
    assert_equal ["fn main() -> std::process::ExitCode {", "    cli::run()", "}"],
                 R2rCore::MainFn.binary_lines(serves: [], entry: ["cli", COMMAND], program: "app")
    lines = R2rCore::MainFn.binary_lines(serves: [], entry: ["cli", COMMAND], commands: [["tools", COMMAND]], program: "app")
    refute(lines.any? { |l| l.include?("serve") || l.include?("runtime") })
    assert_includes lines, "    if word(1) == Some(\"tools\") {"
    assert_raises(R2rCore::MainFn::Error) { R2rCore::MainFn.binary_lines(serves: [], entry: nil, program: "app") }
  end

  def test_several_servers_run_together_or_one_by_name
    lines = R2rCore::MainFn.binary_lines(serves: [["daemon", SERVER], ["indexer", SERVER]], entry: nil, program: "app")
    all = lines.index("            None if args.len() == 2 => runtime.block_on(async {")
    assert_equal ["                tokio::select! {",
                  "                    code = daemon::run() => code,",
                  "                    code = indexer::run() => code,",
                  "                }",
                  "            }),",
                  "            Some(\"daemon\") => runtime.block_on(daemon::run()),",
                  "            Some(\"indexer\") => runtime.block_on(indexer::run()),"], lines[all + 1, 7]
    assert_includes lines, "                eprintln!(\"usage: app serve [daemon|indexer]\");"
    assert_equal ["    eprintln!(\"usage: app serve [daemon|indexer]\");", "    std::process::ExitCode::from(2)", "}"], lines.last(3)
  end

  def test_several_servers_need_async_entries
    err = assert_raises(R2rCore::MainFn::Error) do
      R2rCore::MainFn.binary_lines(serves: [["daemon", SERVER], ["old", COMMAND]], entry: nil, program: "app")
    end
    assert_includes err.message, "part `old`"
  end

  def test_a_command_part_runs_under_its_name_over_the_rest_of_the_arguments
    lines = R2rCore::MainFn.binary_lines(serves: [["daemon", SERVER]], entry: ["cli", COMMAND], commands: [["tools", COMMAND]], program: "app")
    at = lines.index("    if word(1) == Some(\"tools\") {")
    assert_equal ["        let mut argv = vec![std::ffi::OsString::from(\"app tools\")];",
                  "        argv.extend(args.iter().skip(2).cloned());",
                  "        return tools::run_from(argv);",
                  "    }",
                  "    cli::run()",
                  "}"], lines[at + 1..]
  end

  def test_a_sync_served_part_needs_no_runtime
    lines = R2rCore::MainFn.binary_lines(serves: [["daemon", COMMAND]], entry: ["cli", COMMAND], program: "app")
    assert_includes lines, "            None if args.len() == 2 => daemon::run(),"
    refute(lines.any? { |l| l.include?("tokio") })
  end

  FLAG = { name: "port", env: "MCP_PORT", default: "8765", placeholder: "PORT" }

  def test_a_served_part_with_a_flag_takes_it_after_serve_and_hands_it_to_the_part
    lines = R2rCore::MainFn.binary_lines(serves: [["daemon", SERVER]], entry: ["cli", COMMAND], program: "app", flags: { "daemon" => FLAG })
    assert_includes lines, "        daemon::set_flag(\"app\", daemon_flag);"
    assert_includes lines, "        return runtime.block_on(daemon::run());"
    assert_includes lines, "                \"--port\" => &mut daemon_flag,"
    assert_includes lines, "                    println!(\"{}\", \"usage: app serve [daemon] [--port PORT]\\n\\n  --port PORT   (env MCP_PORT, default 8765)\");"
  end

  INDEX_FLAG = { name: "index-port", env: "INDEXER_PORT", default: "8766", placeholder: "INDEX_PORT" }

  def test_several_served_parts_take_their_flags_and_a_named_part_only_its_own
    serves = [["daemon", SERVER], ["indexer", SERVER]]
    lines = R2rCore::MainFn.binary_lines(serves: serves, entry: nil, program: "app", flags: { "daemon" => FLAG, "indexer" => INDEX_FLAG })
    assert_includes lines, "                \"--port\" if part.is_none() || part == Some(\"daemon\") => &mut daemon_flag,"
    assert_includes lines, "                \"--index-port\" if part.is_none() || part == Some(\"indexer\") => &mut indexer_flag,"
    assert_includes lines, "        daemon::set_flag(\"app\", daemon_flag);"
    assert_includes lines, "        indexer::set_flag(\"app\", indexer_flag);"
    assert_includes lines, "            Some(\"daemon\") => runtime.block_on(daemon::run()),"
    assert_includes lines, "            _ => runtime.block_on(indexer::run()),"
    assert_includes lines, "                    eprintln!(\"usage: app serve [daemon|indexer] [--port PORT] [--index-port INDEX_PORT]\");"
    assert_includes lines.join("\n"), "  --index-port INDEX_PORT   (indexer: env INDEXER_PORT, default 8766)"
    one = R2rCore::MainFn.binary_lines(serves: serves, entry: nil, program: "app", flags: { "indexer" => INDEX_FLAG })
    assert_includes one, "                    eprintln!(\"usage: app serve [daemon|indexer] [--index-port INDEX_PORT]\");"
    refute_includes one.join("\n"), "daemon::set_flag"
  end

  def test_served_parts_whose_flags_clash_are_refused
    serves = [["daemon", SERVER], ["indexer", SERVER]]
    e = assert_raises(R2rCore::MainFn::Error) do
      R2rCore::MainFn.binary_lines(serves: serves, entry: nil, program: "app", flags: { "daemon" => FLAG, "indexer" => FLAG.merge(env: "OTHER") })
    end
    assert_includes e.message, "parts `daemon` and `indexer` both take `--port` after `serve`"
    e = assert_raises(R2rCore::MainFn::Error) do
      R2rCore::MainFn.binary_lines(serves: serves, entry: nil, program: "app", flags: { "daemon" => FLAG, "indexer" => INDEX_FLAG.merge(env: "MCP_PORT") })
    end
    assert_includes e.message, "parts `daemon` and `indexer` both read the variable `MCP_PORT`"
  end

  def test_without_an_entry_part_other_arguments_print_usage_and_exit_2
    lines = R2rCore::MainFn.binary_lines(serves: [["daemon", SERVER]], entry: nil, commands: [["tools", COMMAND]], program: "app")
    assert_equal ["    eprintln!(\"usage: app serve | app tools ...\");", "    std::process::ExitCode::from(2)", "}"], lines.last(3)
  end
end
