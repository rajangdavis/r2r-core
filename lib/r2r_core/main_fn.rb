# frozen_string_literal: true

module R2rCore
  # Writes the Rust `main` of a generated crate. A dialect's part exposes an entry function (a Dialects::Entry) that
  # returns `std::process::ExitCode`; the kernel's `main` calls it and hands the code to the process.
  module MainFn
    # `code` names the kind (a Diagnostic code) and `parts` the part names the message is about, so a composition can
    # point at them.
    class Error < StandardError
      attr_reader :code, :parts

      def initialize(message, code: "E-MAIN", parts: [])
        super(message)
        @code = code
        @parts = parts
      end
    end

    # The lines of `main` for these entries. One entry for now; a crate composing several parts is not built yet.
    def self.lines(entries)
      raise Error.new("no entry to call from main", code: "E-MAIN-NO-ENTRY") if entries.empty?
      raise Error.new("main calling #{entries.size} entries is not built yet", code: "E-MAIN-MANY-ENTRIES") if entries.size > 1

      entry = entries.first
      call = "#{entry.fn}()#{'.await' if entry.async}"
      [*entry.attribute,
       "#{'async ' if entry.async}fn main() -> std::process::ExitCode {",
       "    #{call}",
       "}"]
    end

    # The lines of `main` for a binary of several parts. Every part is [module name, Entry].
    #   (no `serve` command at all when `serves` is empty: a binary that only consumes a contract part)
    #   PROGRAM serve         runs every part of `serves` in one process; it ends, with that part's exit code, when
    #                         the first of them stops (async entries on one tokio runtime built here)
    #   PROGRAM serve NAME    runs that one served part
    #   PROGRAM NAME ...      runs the part NAME of `commands` over the rest of the arguments (its Entry's `from`)
    #   anything else         runs `entry` with the arguments untouched; without an entry part it prints a usage line
    #                         and exits 2
    #   (a `main_thread` entry, run as `entry` or as a command, keeps the main thread; the binary's served parts are
    #   started first on a background thread, with their flags from the environment or their defaults)

    #   (a served part with a `serve_flag` (Dialects::Part) in `flags`, { part name => flag }:
    #   `PROGRAM serve [NAME] --FLAG VALUE` / `--FLAG=VALUE` hands the value to the part's `set_flag`, `--help` prints it;
    #   with NAME only that part's flag is taken, without it every served part's; two served parts whose flags have the
    #   same name or the same variable are refused here)
    def self.binary_lines(serves:, entry:, program:, commands: [], flags: {})
      raise Error.new("no part to serve and no entry to call", code: "E-MAIN-NO-ENTRY") if serves.empty? && entry.nil?
      if serves.size > 1 && (sync = serves.find { |_, e| !e.async })
        raise Error.new("part `#{sync[0]}` serves without an async entry; several such servers in one process are not built yet",
                        code: "E-MAIN-SYNC-SERVE", parts: [sync[0]])
      end

      names = serves.map(&:first)
      usage = [*("#{program} serve#{" [#{names.join('|')}]" if names.size > 1}" unless serves.empty?),
               *commands.map { |mod, _| "#{program} #{mod} ..." }]
      call = ->((mod, e)) { e.async ? "runtime.block_on(#{mod}::#{e.fn}())" : "#{mod}::#{e.fn}()" }
      all =
        if serves.size == 1
          ["            None if args.len() == 2 => #{call.call(serves[0])},"]
        else
          ["            None if args.len() == 2 => runtime.block_on(async {",
           "                tokio::select! {",
           *serves.map { |mod, e| "                    code = #{mod}::#{e.fn}() => code," },
           "                }",
           "            }),"]
        end
      runtime =
        if serves.any? { |_, e| e.async }
          ["        let runtime = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {",
           "            Ok(runtime) => runtime,",
           "            Err(e) => {",
           "                eprintln!(\"cannot start the async runtime: {e}\");",
           "                return std::process::ExitCode::FAILURE;",
           "            }",
           "        };"]
        else
          []
        end
      background = background_lines(serves, flags, program)
      beside = ->(e, indent) { e.main_thread ? background.map { |l| "#{indent}#{l}" } : [] }
      subs = commands.flat_map do |mod, e|
        ["    if word(1) == Some(\"#{mod}\") {",
         *beside.call(e, "        "),
         "        let mut argv = vec![std::ffi::OsString::from(\"#{program} #{mod}\")];",
         "        argv.extend(args.iter().skip(2).cloned());",
         "        return #{mod}::#{e.from}(argv);",
         "    }"]
      end
      rest =
        if entry
          [*beside.call(entry[1], "    "), "    #{entry[0]}::#{entry[1].fn}()"]

        else
          ["    eprintln!(\"usage: #{usage.join(' | ')}\");", "    std::process::ExitCode::from(2)"]
        end
      words =
        if serves.empty? && commands.empty?
          []
        else
          ["    let args: Vec<std::ffi::OsString> = std::env::args_os().collect();",
           "    let word = |i: usize| args.get(i).and_then(|a| a.to_str());"]
        end
      flagged = names.select { |m| flags[m] }
      flagged.combination(2) do |a, b|
        if flags[a][:name] == flags[b][:name]
          raise Error.new("parts `#{a}` and `#{b}` both take `--#{flags[a][:name]}` after `serve`: name the two settings differently",
                          code: "E-MAIN-FLAG-CLASH", parts: [a, b])
        end
        if flags[a][:env] == flags[b][:env]
          raise Error.new("parts `#{a}` and `#{b}` both read the variable `#{flags[a][:env]}`: give the two settings different variables",
                          code: "E-MAIN-ENV-CLASH", parts: [a, b])
        end
      end
      serving =
        if serves.empty?
          []
        elsif flagged.any?
          several = serves.size > 1
          opt = ->(m) { "--#{flags[m][:name]}" }
          shape = "#{program} serve [#{names.join('|')}] #{flagged.map { |m| "[#{opt.call(m)} #{flags[m][:placeholder]}]" }.join(' ')}"
          help = "usage: #{shape}\n\n" + flagged.map do |m|
            "  #{opt.call(m)} #{flags[m][:placeholder]}   (#{"#{m}: " if several}env #{flags[m][:env]}, default #{flags[m][:default]})"
          end.join("\n")
          run =
            if several
              ["        return match part {",
               "            None => runtime.block_on(async {",
               "                tokio::select! {",
               *serves.map { |mod, e| "                    code = #{mod}::#{e.fn}() => code," },
               "                }",
               "            }),",
               *serves[0..-2].map { |s| "            Some(#{s[0].inspect}) => #{call.call(s)}," },
               "            _ => #{call.call(serves[-1])},",
               "        };"]
            else
              ["        return #{call.call(serves[0])};"]
            end
          ["    if word(1) == Some(\"serve\") {",
           *runtime,
           "        let mut rest: Vec<String> = args.iter().skip(2).map(|a| a.to_string_lossy().into_owned()).collect();",
           "        let part = match rest.first().map(String::as_str) {",
           *names.map { |m| "            Some(#{m.inspect}) => Some(#{m.inspect})," },
           "            _ => None,",
           "        };",
           "        if part.is_some() {",
           "            rest.remove(0);",
           "        }",
           *flagged.map { |m| "        let mut #{m}_flag: Option<String> = None;" },
           "        let mut i = 0;",
           "        while i < rest.len() {",
           "            let (name, inline) = match rest[i].split_once('=') {",
           "                Some((name, value)) => (name, Some(value.to_string())),",
           "                None => (rest[i].as_str(), None),",
           "            };",
           "            let slot = match name {",
           "                \"--help\" | \"-h\" => {",
           "                    println!(\"{}\", #{help.inspect});",
           "                    return std::process::ExitCode::SUCCESS;",
           "                }",
           *flagged.map { |m| "                #{opt.call(m).inspect}#{" if part.is_none() || part == Some(#{m.inspect})" if several} => &mut #{m}_flag," },
           "                _ => {",
           "                    eprintln!(\"usage: #{shape}\");",
           "                    return std::process::ExitCode::from(2);",
           "                }",
           "            };",
           "            *slot = match inline {",
           "                Some(value) => {",
           "                    i += 1;",
           "                    Some(value)",
           "                }",
           "                None => match rest.get(i + 1) {",
           "                    Some(value) => {",
           "                        i += 2;",
           "                        Some(value.clone())",
           "                    }",
           "                    None => {",
           "                        eprintln!(\"#{program}: {name} needs a value\");",
           "                        return std::process::ExitCode::from(2);",
           "                    }",
           "                },",
           "            };",
           "        }",
           *flagged.map { |m| "        #{m}::set_flag(#{program.inspect}, #{m}_flag);" },
           *run,
           "    }"]
        else
          ["    if word(1) == Some(\"serve\") {",
           *runtime,
           "        return match word(2) {",
           *all,
           *serves.map { |s| "            Some(\"#{s[0]}\") => #{call.call(s)}," },
           "            _ => {",
           "                eprintln!(\"usage: #{usage.first}\");",
           "                std::process::ExitCode::from(2)",
           "            }",
           "        };",
           "    }"]
        end
      ["fn main() -> std::process::ExitCode {",
       *words,
       *serving,
       *subs,
       *rest,
       "}"]
    end

    # The served parts, started on a thread of their own (async ones on a tokio runtime built there) so a
    # `main_thread` part can keep the main thread. Unindented; empty when nothing is served.
    def self.background_lines(serves, flags, program)
      return [] if serves.empty?

      run =
        if serves.size == 1 && !serves[0][1].async
          ["    let _ = #{serves[0][0]}::#{serves[0][1].fn}();"]
        else
          ["    let runtime = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {",
           "        Ok(runtime) => runtime,",
           "        Err(e) => {",
           "            eprintln!(\"cannot start the async runtime: {e}\");",
           "            return;",
           "        }",
           "    };",
           "    let _ = runtime.block_on(async {",
           "        tokio::select! {",
           *serves.map { |mod, e| "            code = #{mod}::#{e.fn}() => code," },
           "        }",
           "    });"]
        end
      [*serves.filter_map { |mod, _| "#{mod}::set_flag(#{program.inspect}, None);" if flags[mod] },
       "std::thread::spawn(|| {", *run, "});"]
    end

  end
end
