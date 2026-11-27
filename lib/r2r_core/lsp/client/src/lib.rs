//! The client of an app's language servers, r2r-core's crate (R2rCore::Lsp::Client): an app that has a server gets it
//! as a member of its workspace. A server is known by its place among the app's. It is started by the first
//! `opened(server, command, path, text, ..)`, on the thread that calls; a thread of its own reads what it sends. Every
//! file's diagnostics are kept as the server last published them, and the app is handed those of the file in front
//! only (`take`): the file a server was last told of. Only what diagnostics and hover need is spoken: `initialize`, the text
//! of a file (whole, each time), `textDocument/publishDiagnostics`, and `textDocument/hover`, whose answer is left
//! for the store likewise (`take_hovers`). For an app that colors its text (`tokens into:`), each telling of a file's
//! text also asks for its tokens (`textDocument/semanticTokens/full`), left for the store as `take_tokens` hands
//! them. For an app that asks what may stand at a place (`completion into:`), `textDocument/completion` is spoken
//! too, and its answer left for the store as `take_completions` hands it. `definition` asks where a name is declared
//! (`textDocument/definition`) and `symbols` what the app of a file declares (`textDocument/documentSymbol`); these two
//! wait for their answer, a second at most. A server that cannot be started, or that goes away, is said once on stderr
//! and gets nothing more.

use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::process::{ChildStdin, Command, Stdio};
use std::sync::{Arc, LazyLock, Mutex};

/// One diagnostic a language server published. Lines and columns count from 1 (a column in UTF-16 units, as the
/// server counts); `severity` is error, warning, info or hint.
#[derive(Clone, Debug, PartialEq)]
pub struct Diagnostic {
    pub line: i64,
    pub col: i64,
    pub end_line: i64,
    pub end_col: i64,
    pub severity: String,
    pub message: String,
    pub source: String,
    pub code: String,
}

/// The diagnostics of the file a server's app has in front: all the file has now.
#[derive(Debug, PartialEq)]
pub struct Published {
    pub server: usize,
    pub path: String,
    pub items: Vec<Diagnostic>,
}

/// Every file's diagnostics as its server last published them (each publication is all the file has, so the newest
/// replaces the one before whole), and the file each server's app has in front.
#[derive(Default)]
struct Kept {
    by_path: HashMap<(usize, String), Vec<Diagnostic>>,
    front: HashMap<usize, String>,
    /// The servers whose front file's diagnostics the app has not been handed since they last changed.
    due: Vec<usize>,
}

impl Kept {
    /// The app of `server` has the file `path` in front now.
    fn front(&mut self, server: usize, path: &str) {
        if self.front.get(&server).map(String::as_str) != Some(path) {
            self.front.insert(server, path.to_string());
            self.owe(server);
        }
    }

    /// `server` published `items` for the file `path`.
    fn published(&mut self, server: usize, path: String, items: Vec<Diagnostic>) {
        let in_front = self.front.get(&server) == Some(&path);
        self.by_path.insert((server, path), items);
        if in_front {
            self.owe(server);
        }
    }

    fn owe(&mut self, server: usize) {
        if !self.due.contains(&server) {
            self.due.push(server);
        }
    }

    /// The front file's diagnostics of each server that has new ones for it, or a new file in front.
    fn take(&mut self) -> Vec<Published> {
        let mut out = Vec::new();
        for server in std::mem::take(&mut self.due) {
            let Some(path) = self.front.get(&server).cloned() else {
                continue;
            };
            let items = self.by_path.get(&(server, path.clone())).cloned().unwrap_or_default();
            out.push(Published { server, path, items });
        }
        out
    }
}

/// A server's answer to the last `hover` asked of it, as lines of text; none when it knows nothing of the place.
pub struct Hovered {
    pub server: usize,
    pub lines: Vec<String>,
}

/// A server's answer to the last asking for a file's tokens: each line that has any (counted from 1), with its
/// tokens as numbers with a space between: a first character (from 0), how many characters, and a kind (its place in
/// `KINDS`), for each. None when the file has no tokens.
pub struct Tokened {
    pub server: usize,
    pub lines: Vec<(i64, String)>,
}

/// What a server offered at the place of the last `complete` asked of it: the text of each (its `label`) and a line
/// about it (its `detail`, "" without one); none when it offers nothing there.
pub struct Completed {
    pub server: usize,
    pub items: Vec<(String, String)>,
}

/// The kinds of token kept, by their LSP names; a token of another type is dropped. gpui_dsl's TOKEN_KINDS (ir.rb) is
/// this list, and `token_colors:` on a `text` names a color for each.
const KINDS: [&str; 9] = ["comment", "string", "number", "keyword", "type", "variable", "property", "symbol", "function"];

struct Client {
    /// The server's input; `None` when it could not be started or stopped reading.
    stdin: Option<ChildStdin>,
    /// Whether the server has answered `initialize`. Until then what is to be sent waits in `waiting`.
    ready: bool,
    waiting: Vec<Value>,
    /// The version last sent of each file the server was told of, by URI.
    versions: HashMap<String, i64>,
    /// The id of the last request sent (`initialize` is 1), and that of the last `hover`: an answer to an earlier
    /// hover is dropped.
    last_id: i64,
    hover_id: i64,
    /// The id of the last `complete`: an answer to an earlier one is dropped.
    complete_id: i64,
    /// The id of the last asking for tokens, and the text the server had been told then: an answer counts in
    /// UTF-16 units, and the text says which characters those are.
    tokens_id: i64,
    tokens_text: String,
    /// The file (its URI) the last asking for tokens was about, and for each file the tokens last answered with the
    /// text they are of: a file told again with that text has them back at once, and the server is not asked.
    tokens_uri: String,
    tokens_kept: HashMap<String, (String, Vec<(i64, String)>)>,
    /// For each token type of the server's legend, its place in `KINDS`, when it has one.
    legend: Vec<Option<usize>>,
}

static CLIENTS: Mutex<Vec<Option<Arc<Mutex<Client>>>>> = Mutex::new(Vec::new());
static KEPT: LazyLock<Mutex<Kept>> = LazyLock::new(|| Mutex::new(Kept::default()));
static HOVERS: Mutex<Vec<Hovered>> = Mutex::new(Vec::new());
static TOKENS: Mutex<Vec<Tokened>> = Mutex::new(Vec::new());
static COMPLETIONS: Mutex<Vec<Completed>> = Mutex::new(Vec::new());
/// Each `definition` or `symbols` that waits for its answer: its server, the id of its request, what reads the
/// answer, and where it goes.
static DEFINITIONS: Mutex<Vec<(usize, i64, fn(&Value) -> String, std::sync::mpsc::Sender<String>)>> = Mutex::new(Vec::new());

/// For each server whose file in front has other diagnostics than at the last call (the server published for it, or
/// another file came in front), all that file has now.
pub fn take() -> Vec<Published> {
    KEPT.lock().unwrap().take()
}

/// Every file server `server` has published diagnostics for that currently has at least one error or warning,
/// sorted by path, one row per file: `errors\twarnings\tpath` (the path is absolute).
pub fn problem_files(server: usize) -> String {
    let mut rows: Vec<(String, usize, usize)> = KEPT
        .lock()
        .unwrap()
        .by_path
        .iter()
        .filter(|((s, _), _)| *s == server)
        .filter_map(|((_, path), items)| {
            let errors = items.iter().filter(|d| d.severity == "error").count();
            let warnings = items.iter().filter(|d| d.severity == "warning").count();
            if errors > 0 || warnings > 0 { Some((path.clone(), errors, warnings)) } else { None }
        })
        .collect();
    rows.sort_by(|a, b| a.0.cmp(&b.0));
    rows.into_iter().map(|(p, e, w)| format!("{e}\t{w}\t{p}")).collect::<Vec<_>>().join("\n")
}

/// Tells server `server` (started with `command` if this is its first call) the text the file `path` has now, which
/// makes it the file in front. `path` is absolute. With `tokens`, the file's tokens are asked for too; the answer
/// comes with `take_tokens`.
pub fn opened(server: usize, command: &[&str], path: &str, text: &str, tokens: bool) {
    KEPT.lock().unwrap().front(server, path);
    let client = client(server, command);
    let mut c = client.lock().unwrap();
    if c.stdin.is_none() {
        return;
    }
    let uri = uri_of(path);
    let version = {
        let v = c.versions.entry(uri.clone()).or_insert(0);
        *v += 1;
        *v
    };
    let message = if version == 1 {
        let doc = json!({ "uri": uri, "languageId": "ruby", "version": version, "text": text });
        json!({ "jsonrpc": "2.0", "method": "textDocument/didOpen", "params": { "textDocument": doc } })
    } else {
        let params = json!({ "textDocument": { "uri": uri, "version": version }, "contentChanges": [{ "text": text }] });
        json!({ "jsonrpc": "2.0", "method": "textDocument/didChange", "params": params })
    };
    c.post(message);
    if tokens {
        let kept = c.tokens_kept.get(&uri).filter(|(of, _)| of == text).map(|(_, lines)| lines.clone());
        if let Some(lines) = kept {
            // No answer has the id 0: one still on its way, for another file or an older text, is dropped.
            c.tokens_id = 0;
            TOKENS.lock().unwrap().push(Tokened { server, lines });
            return;
        }
        c.last_id += 1;
        c.tokens_id = c.last_id;
        c.tokens_text = text.to_string();
        c.tokens_uri = uri.clone();
        let params = json!({ "textDocument": { "uri": uri } });
        let ask = json!({ "jsonrpc": "2.0", "id": c.tokens_id, "method": "textDocument/semanticTokens/full", "params": params });
        c.post(ask);
    }
}

/// Starts server `server` with `command` when it is not running: an app that wants its server ready before the first
/// file is told (`opened` starts it too).
pub fn wake(server: usize, command: &[&str]) {
    client(server, command);
}

/// Ends server `server`: its input is closed, which a server takes as its end, and it is forgotten, so the next `wake`
/// or `opened` starts another, which is told every file afresh.
pub fn stop(server: usize) {
    let gone = CLIENTS.lock().unwrap().get_mut(server).and_then(Option::take);
    if let Some(client) = gone {
        client.lock().unwrap().stdin = None;
    }
    KEPT.lock().unwrap().by_path.retain(|(s, _), _| *s != server);
}

/// The answers to the askings for tokens that came since the last call.
pub fn take_tokens() -> Vec<Tokened> {
    std::mem::take(&mut *TOKENS.lock().unwrap())
}

/// The answers to `hover` that came since the last call.
pub fn take_hovers() -> Vec<Hovered> {
    std::mem::take(&mut *HOVERS.lock().unwrap())
}

/// Asks server `server` what it knows of line `line`, column `col` (both from 1, the column in UTF-16 units) of the
/// file `path`, which it must have been told of (`opened`); the answer comes with `take_hovers`.
pub fn hover(server: usize, command: &[&str], path: &str, line: i64, col: i64) {
    let client = client(server, command);
    let mut c = client.lock().unwrap();
    let uri = uri_of(path);
    if c.stdin.is_none() || !c.versions.contains_key(&uri) {
        return;
    }
    c.last_id += 1;
    c.hover_id = c.last_id;
    let params = json!({ "textDocument": { "uri": uri }, "position": { "line": line - 1, "character": col - 1 } });
    let message = json!({ "jsonrpc": "2.0", "id": c.hover_id, "method": "textDocument/hover", "params": params });
    c.post(message);
}

/// The answers to `complete` that came since the last call.
pub fn take_completions() -> Vec<Completed> {
    std::mem::take(&mut *COMPLETIONS.lock().unwrap())
}

/// Asks server `server` what may stand at line `line`, column `col` (both from 1, the column in UTF-16 units) of the
/// file `path`, which it must have been told of (`opened`); the answer comes with `take_completions`.
pub fn complete(server: usize, command: &[&str], path: &str, line: i64, col: i64) {
    let client = client(server, command);
    let mut c = client.lock().unwrap();
    let uri = uri_of(path);
    if c.stdin.is_none() || !c.versions.contains_key(&uri) {
        return;
    }
    c.last_id += 1;
    c.complete_id = c.last_id;
    let params = json!({ "textDocument": { "uri": uri }, "position": { "line": line - 1, "character": col - 1 } });
    let message = json!({ "jsonrpc": "2.0", "id": c.complete_id, "method": "textDocument/completion", "params": params });
    c.post(message);
}

/// Asks server `server` where the name at line `line`, column `col` (both from 1, the column in UTF-16 units) of the
/// file `path` is declared, and waits for the answer, a second at most: "line\tcol\tpath" (counted likewise, the path
/// absolute), or "" when the server knows no such place, was not told of the file, or did not answer in time.
pub fn definition(server: usize, command: &[&str], path: &str, line: i64, col: i64) -> String {
    asked(server, command, path, "textDocument/definition", json!({ "line": line - 1, "character": col - 1 }), definition_place)
}

/// Asks server `server` what the app the file `path` is part of declares, and waits for the answer, a second at
/// most: a row for each symbol, "id\tlabel\tparent\tkind\tline\tcol\tpath". `label` is its name, `parent` the id of
/// the one it is in ("" at the top), `id` the parent's, a `/`, and the name; `kind` is LSP's number (3 for a
/// namespace); line and column count from 1 and the path is absolute. `path` may be a folder: `r2r lsp` answers
/// with the composition in it. "" when the server knows none or did not answer in time.
pub fn symbols(server: usize, command: &[&str], path: &str) -> String {
    asked(server, command, path, "textDocument/documentSymbol", Value::Null, symbol_rows)
}

/// One request about the file `path` (at `position`, unless that is null), waited for a second at most: what `read`
/// makes of the answer, or "".
fn asked(server: usize, command: &[&str], path: &str, method: &str, position: Value, read: fn(&Value) -> String) -> String {
    let (answer, waiting) = std::sync::mpsc::channel();
    {
        // The client is let go before the wait: the thread that reads the answer takes it.
        let client = client(server, command);
        let mut c = client.lock().unwrap();
        let uri = uri_of(path);
        // A place is in a text the server was told; the symbols may be asked of a path it was not told (a folder).
        if c.stdin.is_none() || (!position.is_null() && !c.versions.contains_key(&uri)) {
            return String::new();
        }
        c.last_id += 1;
        let id = c.last_id;
        DEFINITIONS.lock().unwrap().push((server, id, read, answer));
        let mut params = json!({ "textDocument": { "uri": uri } });
        if !position.is_null() {
            params["position"] = position;
        }
        let message = json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params });
        c.post(message);
    }
    waiting.recv_timeout(std::time::Duration::from_secs(1)).unwrap_or_default()
}

fn client(server: usize, command: &[&str]) -> Arc<Mutex<Client>> {
    let mut all = CLIENTS.lock().unwrap();
    if all.len() <= server {
        all.resize(server + 1, None);
    }
    if let Some(c) = &all[server] {
        return c.clone();
    }
    let client = Client { stdin: None, ready: false, waiting: Vec::new(), versions: HashMap::new(), last_id: 1, hover_id: 0, complete_id: 0, tokens_id: 0, tokens_text: String::new(), tokens_uri: String::new(), tokens_kept: HashMap::new(), legend: Vec::new() };
    let c = Arc::new(Mutex::new(client));
    all[server] = Some(c.clone());
    start(server, command, &c);
    c
}

fn start(server: usize, command: &[&str], client: &Arc<Mutex<Client>>) {
    let spawned = Command::new(command[0]).args(&command[1..]).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn();
    let mut child = match spawned {
        Ok(child) => child,
        Err(e) => {
            eprintln!("language server `{}`: cannot start it: {e}", command.join(" "));
            return;
        }
    };
    let (Some(stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
        return;
    };
    let mut c = client.lock().unwrap();
    c.stdin = Some(stdin);
    let root = std::env::current_dir().ok().map(|d| uri_of(&d.to_string_lossy()));
    let params = json!({ "processId": std::process::id(), "rootUri": root, "capabilities": {} });
    c.send(&json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": params }));
    let client = client.clone();
    std::thread::spawn(move || {
        let mut reader = BufReader::new(stdout);
        while let Some(message) = read_message(&mut reader) {
            received(server, &client, &message);
        }
        let _ = child.wait();
    });
}

impl Client {
    /// Sends a message, or keeps it until the server has answered `initialize`.
    fn post(&mut self, message: Value) {
        if self.ready {
            self.send(&message);
        } else {
            self.waiting.push(message);
        }
    }

    fn send(&mut self, message: &Value) {
        let Some(stdin) = self.stdin.as_mut() else {
            return;
        };
        let body = message.to_string();
        let sent = write!(stdin, "Content-Length: {}\r\n\r\n{body}", body.len()).and_then(|_| stdin.flush());
        if let Err(e) = sent {
            eprintln!("language server: it takes no more: {e}");
            self.stdin = None;
        }
    }
}

/// One message: its headers (only `Content-Length` matters), a blank line, that many bytes of JSON. `None` at the end
/// of the server's output, or at a message that cannot be read.
fn read_message(reader: &mut impl BufRead) -> Option<Value> {
    let mut length = 0usize;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).ok()? == 0 {
            return None;
        }
        let line = line.trim_end();
        if line.is_empty() {
            break;
        }
        if let Some(n) = line.strip_prefix("Content-Length:") {
            length = n.trim().parse().ok()?;
        }
    }
    let mut body = vec![0u8; length];
    reader.read_exact(&mut body).ok()?;
    serde_json::from_slice(&body).ok()
}

fn received(server: usize, client: &Arc<Mutex<Client>>, message: &Value) {
    let method = message["method"].as_str();
    if method.is_none() && message["id"] == 1 {
        // The answer to `initialize`: the server may now be told of files.
        let mut c = client.lock().unwrap();
        let types = message["result"]["capabilities"]["semanticTokensProvider"]["legend"]["tokenTypes"].as_array();
        c.legend = types.into_iter().flatten().map(|t| KINDS.iter().position(|k| Some(*k) == t.as_str())).collect();
        c.send(&json!({ "jsonrpc": "2.0", "method": "initialized", "params": {} }));
        c.ready = true;
        for waiting in std::mem::take(&mut c.waiting) {
            c.send(&waiting);
        }
    } else if method == Some("textDocument/publishDiagnostics") {
        let params = &message["params"];
        let Some(path) = params["uri"].as_str().and_then(path_of) else {
            return;
        };
        let items = params["diagnostics"].as_array().map(|all| all.iter().map(diagnostic).collect()).unwrap_or_default();
        KEPT.lock().unwrap().published(server, path, items);
    } else if method.is_none() {
        // An answer to a request: only the ones to the last `hover`, the last `complete` and the last asking for
        // tokens are still wanted.
        let id = message["id"].as_i64();
        let asked = {
            let mut all = DEFINITIONS.lock().unwrap();
            all.iter().position(|(s, i, _, _)| *s == server && Some(*i) == id).map(|at| all.remove(at))
        };
        if let Some((_, _, read, answer)) = asked {
            // A `definition` that gave up waiting is gone, and its answer with it.
            let _ = answer.send(read(&message["result"]));
            return;
        }
        let mut c = client.lock().unwrap();
        if id == Some(c.hover_id) {
            let lines = hover_text(&message["result"]["contents"]).lines().map(String::from).collect();
            HOVERS.lock().unwrap().push(Hovered { server, lines });
        } else if id == Some(c.complete_id) {
            let items = completion_items(&message["result"]);
            COMPLETIONS.lock().unwrap().push(Completed { server, items });
        } else if id == Some(c.tokens_id) {
            let lines = token_lines(&message["result"]["data"], &c.legend, &c.tokens_text);
            let (uri, text) = (c.tokens_uri.clone(), c.tokens_text.clone());
            c.tokens_kept.insert(uri, (text, lines.clone()));
            TOKENS.lock().unwrap().push(Tokened { server, lines });
        }
    } else if method.is_some() && !message["id"].is_null() {
        // A request of the server's own (its configuration, say): answered with nothing, so that it does not wait.
        client.lock().unwrap().send(&json!({ "jsonrpc": "2.0", "id": message["id"], "result": null }));
    }
}

/// The tokens of an answer (`data`: five numbers a token, its line and character counted from the token before, its
/// length, its type, its modifiers) as `Tokened` holds them: by line, in characters of `text`, each of a kind kept.
fn token_lines(data: &Value, legend: &[Option<usize>], text: &str) -> Vec<(i64, String)> {
    let rows: Vec<&str> = text.split('\n').collect();
    // How many characters of a line come before a place counted in UTF-16 units.
    let chars = |row: &str, units: i64| {
        let mut seen = 0;
        row.chars().take_while(|c| { seen += c.len_utf16() as i64; seen <= units }).count() as i64
    };
    let numbers: Vec<i64> = data.as_array().into_iter().flatten().filter_map(Value::as_i64).collect();
    let mut out: Vec<(i64, String)> = Vec::new();
    let (mut line, mut at) = (0i64, 0i64);
    for token in numbers.chunks_exact(5) {
        at = if token[0] == 0 { at + token[1] } else { token[1] };
        line += token[0];
        let kind = usize::try_from(token[3]).ok().and_then(|t| legend.get(t).copied().flatten());
        let (Some(row), Some(kind)) = (usize::try_from(line).ok().and_then(|l| rows.get(l).copied()), kind) else {
            continue;
        };
        let from = chars(row, at);
        let run = format!("{from} {} {kind}", chars(row, at + token[2]) - from);
        match out.last_mut() {
            Some((l, runs)) if *l == line + 1 => {
                runs.push(' ');
                runs.push_str(&run);
            }
            _ => out.push((line + 1, run)),
        }
    }
    out
}

/// The items of a completion's answer (a list, or a `{ items }`): the `label` of each and its `detail`.
fn completion_items(result: &Value) -> Vec<(String, String)> {
    let items = result.as_array().or_else(|| result["items"].as_array());
    let text = |v: &Value| v.as_str().unwrap_or("").to_string();
    items.into_iter().flatten().map(|i| (text(&i["label"]), text(&i["detail"]))).filter(|(label, _)| !label.is_empty()).collect()
}

/// The place of a definition's answer (a location, or several: the first; with `uri` and `range`, or `targetUri` and
/// `targetSelectionRange`) as `definition` hands it: "line\tcol\tpath", line and column from 1. "" for no place.
fn definition_place(result: &Value) -> String {
    let first = result.as_array().and_then(|all| all.first()).unwrap_or(result);
    let uri = first["uri"].as_str().or_else(|| first["targetUri"].as_str());
    let range = if first["range"].is_object() { &first["range"] } else { &first["targetSelectionRange"] };
    match (uri.and_then(path_of), range["start"]["line"].as_i64(), range["start"]["character"].as_i64()) {
        (Some(path), Some(line), Some(col)) => format!("{}\t{}\t{path}", line + 1, col + 1),
        _ => String::new(),
    }
}

/// The symbols of an answer (each a SymbolInformation) as `symbols` hands them, a row each. One without a place
/// is left out.
fn symbol_rows(result: &Value) -> String {
    let text = |v: &Value| v.as_str().unwrap_or("").replace(['\t', '\n'], " ");
    let rows = result.as_array().into_iter().flatten().filter_map(|s| {
        let (name, parent) = (text(&s["name"]), text(&s["containerName"]));
        let path = s["location"]["uri"].as_str().and_then(path_of)?;
        let start = &s["location"]["range"]["start"];
        let at = |part: &str| start[part].as_i64().unwrap_or(0) + 1;
        let id = if parent.is_empty() { name.clone() } else { format!("{parent}/{name}") };
        Some(format!("{id}\t{name}\t{parent}\t{}\t{}\t{}\t{path}", s["kind"].as_i64().unwrap_or(0), at("line"), at("character")))
    });
    rows.collect::<Vec<_>>().join("\n")
}

/// The text of a hover's `contents`: a string, a `{ value }` (markup, or a marked string), or several of either.
fn hover_text(contents: &Value) -> String {
    match contents {
        Value::String(s) => s.clone(),
        Value::Array(all) => all.iter().map(hover_text).filter(|s| !s.is_empty()).collect::<Vec<_>>().join("\n\n"),
        Value::Object(_) => contents["value"].as_str().unwrap_or("").to_string(),
        _ => String::new(),
    }
}

fn diagnostic(d: &Value) -> Diagnostic {
    let at = |end: &str, part: &str| d["range"][end][part].as_i64().unwrap_or(0) + 1;
    let text = |v: &Value| match v {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        other => other.to_string(),
    };
    let severity = match d["severity"].as_i64() {
        Some(2) => "warning",
        Some(3) => "info",
        Some(4) => "hint",
        _ => "error",
    };
    Diagnostic {
        line: at("start", "line"),
        col: at("start", "character"),
        end_line: at("end", "line"),
        end_col: at("end", "character"),
        severity: severity.to_string(),
        message: text(&d["message"]),
        source: text(&d["source"]),
        code: text(&d["code"]),
    }
}

/// `file://` and the path, each byte that is not a letter, a digit or one of `/-._~` as `%XX`.
fn uri_of(path: &str) -> String {
    let mut uri = String::from("file://");
    for b in path.bytes() {
        if b.is_ascii_alphanumeric() || b"/-._~".contains(&b) {
            uri.push(b as char);
        } else {
            uri.push_str(&format!("%{b:02X}"));
        }
    }
    uri
}

/// The path of a `file://` URI, its `%XX` read back as bytes.
fn path_of(uri: &str) -> Option<String> {
    let rest = uri.strip_prefix("file://")?;
    let bytes = rest.as_bytes();
    let mut path = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let coded = if bytes[i] == b'%' { rest.get(i + 1..i + 3).and_then(|hex| u8::from_str_radix(hex, 16).ok()) } else { None };
        match coded {
            Some(b) => {
                path.push(b);
                i += 3;
            }
            None => {
                path.push(bytes[i]);
                i += 1;
            }
        }
    }
    String::from_utf8(path).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn problem(message: &str) -> Diagnostic {
        let s = String::new;
        Diagnostic { line: 1, col: 1, end_line: 1, end_col: 2, severity: "error".to_string(), message: message.to_string(), source: s(), code: s() }
    }

    #[test]
    fn only_the_file_in_front_is_handed_over() {
        let mut kept = Kept::default();
        kept.front(0, "/a.rbst");
        kept.published(0, "/b.rbst".to_string(), vec![problem("in b")]);
        kept.published(0, "/a.rbst".to_string(), vec![problem("in a")]);
        assert_eq!(kept.take(), vec![Published { server: 0, path: "/a.rbst".to_string(), items: vec![problem("in a")] }]);
        assert!(kept.take().is_empty(), "nothing new, nothing handed");
    }

    #[test]
    fn a_file_coming_in_front_brings_what_was_kept_for_it() {
        let mut kept = Kept::default();
        kept.front(0, "/a.rbst");
        kept.published(0, "/b.rbst".to_string(), vec![problem("in b")]);
        kept.take();
        kept.front(0, "/b.rbst");
        assert_eq!(kept.take(), vec![Published { server: 0, path: "/b.rbst".to_string(), items: vec![problem("in b")] }]);
        kept.front(0, "/c.rbst");
        assert_eq!(kept.take(), vec![Published { server: 0, path: "/c.rbst".to_string(), items: vec![] }], "a file nothing was published for has none");
    }

    #[test]
    fn a_file_found_clean_loses_its_diagnostics() {
        let mut kept = Kept::default();
        kept.front(0, "/a.rbst");
        kept.published(0, "/a.rbst".to_string(), vec![problem("in a")]);
        kept.take();
        kept.published(0, "/a.rbst".to_string(), vec![]);
        assert_eq!(kept.take(), vec![Published { server: 0, path: "/a.rbst".to_string(), items: vec![] }]);
    }

    #[test]
    fn a_definition_is_its_first_place_counted_from_one() {
        let place = json!({ "uri": "file:///a%20b/c.rbst", "range": { "start": { "line": 2, "character": 4 }, "end": { "line": 2, "character": 4 } } });
        assert_eq!(definition_place(&place), "3\t5\t/a b/c.rbst");
        assert_eq!(definition_place(&json!([place])), "3\t5\t/a b/c.rbst");
        assert_eq!(definition_place(&Value::Null), "");
    }

    #[test]
    fn symbols_are_rows_with_the_id_of_the_one_each_is_in() {
        let at = |line: i64| json!({ "uri": "file:///a.rbst", "range": { "start": { "line": line, "character": 2 }, "end": { "line": line, "character": 2 } } });
        let found = json!([{ "name": "app", "kind": 3, "location": at(0), "containerName": "" },
                           { "name": "action go", "kind": 12, "location": at(4), "containerName": "app" }]);
        assert_eq!(symbol_rows(&found), "app\tapp\t\t3\t1\t3\t/a.rbst\napp/action go\taction go\tapp\t12\t5\t3\t/a.rbst");
        assert_eq!(symbol_rows(&Value::Null), "");
    }

    #[test]
    fn a_uri_is_read_back_as_the_path_it_was_made_of() {
        assert_eq!(uri_of("/a b/c.rbst"), "file:///a%20b/c.rbst");
        assert_eq!(path_of("file:///a%20b/c.rbst").as_deref(), Some("/a b/c.rbst"));
    }
}
