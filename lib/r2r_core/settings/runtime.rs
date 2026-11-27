// The r2r settings runtime: the safe, std-only Rust that resolves one declared setting. One copy, pasted into a crate by
// R2rCore::Settings.runtime. Pure: the caller passes the environment value in, nothing here reads the environment.
// Order, fixed: command-line flag, then environment variable, then default.
//   flag and env both present   the flag wins and `warning` says so (also when the two values are equal)
//   only env present            the env value, no warning
//   neither                     the default, no warning
//   no source at all            an error naming both the flag and the variable (`set --port or CALCULATOR_PORT`)
// A typed value is parsed after resolving, by `parse`: a value that does not parse is an error naming the source it came
// from (never the next source down).
pub mod settings {
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub struct Resolved {
        pub value: String,
        pub warning: Option<String>,
        /// Where the value came from, for error messages: `--port`, `CALCULATOR_PORT` or `the default of --port`.
        pub source: String,
    }

    /// `flag_name` is the flag without its dashes (`port` for `--port`).
    pub fn resolve(
        flag_name: &str,
        flag: Option<&str>,
        env_name: &str,
        env: Option<&str>,
        default: Option<&str>,
    ) -> Result<Resolved, String> {
        if let Some(f) = flag {
            let warning = env.map(|e| format!("--{flag_name} {f} overrides {env_name}={e}"));
            return Ok(Resolved { value: f.to_string(), warning, source: format!("--{flag_name}") });
        }
        if let Some(e) = env {
            return Ok(Resolved { value: e.to_string(), warning: None, source: env_name.to_string() });
        }
        if let Some(d) = default {
            return Ok(Resolved { value: d.to_string(), warning: None, source: format!("the default of --{flag_name}") });
        }
        Err(format!("set --{flag_name} or {env_name}"))
    }

    /// An error `message` (its first line unchanged) followed by where the setting is declared and a fix, laid out as
    /// the kernel's diagnostics are: the declaration line (`line` of `path`, its text `source`), then `fix:`.
    #[allow(dead_code)]
    pub fn explain(message: String, path: &str, line: usize, source: &str, fix: &str) -> String {
        let width = line.to_string().len();
        let gutter = " ".repeat(width + 2);
        format!("{message}\n{}--> {path}:{line}\n{gutter}|\n {line} | {source}\n{gutter}= fix: {fix}", " ".repeat(width + 1))
    }

    /// The resolved value as a `T` (a port number, say); the error names the source the text came from.
    pub fn parse<T: std::str::FromStr>(resolved: &Resolved) -> Result<T, String>
    where
        T::Err: std::fmt::Display,
    {
        resolved
            .value
            .parse::<T>()
            .map_err(|e| format!("{}: cannot use {:?}: {e}", resolved.source, resolved.value))
    }
}
