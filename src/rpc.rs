//! An agent backend that runs `malachi -mode rpc` as a child process and
//! speaks its JSONL protocol (tau's, after Pi's): commands with an `id` in on
//! stdin, responses with that `id` and events out on stdout.

use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::oneshot;

use viewer::Event;

use crate::agents::{AgentHandle, Config, Hub, Outcome, Usage};

/// How long malachi gets to answer a command (not to finish a run).
const RESPONSE_TIMEOUT: Duration = Duration::from_secs(30);

/// Tool arguments and output are cut to this many characters in events.
const DETAIL_CHARS: usize = 400;

pub struct RpcAgent {
    stdin: tokio::sync::Mutex<ChildStdin>,
    child: Mutex<Option<Child>>,
    pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>>,
    next_request: AtomicU64,
    /// The `-role` file this agent was started with, removed with it.
    role_file: Option<PathBuf>,
}

impl RpcAgent {
    pub async fn spawn(hub: &'static Hub, id: u64, handle: Arc<AgentHandle>, cfg: &Config) -> Result<RpcAgent, String> {
        let mut cmd = Command::new(&cfg.malachi);
        cmd.args(["-mode", "rpc", "-cwd", &cfg.cwd]);
        cmd.args(["-network", if cfg.network { "on" } else { "off" }]);
        if !cfg.model.is_empty() {
            cmd.args(["--model", &cfg.model]);
        }
        if !cfg.thinking.is_empty() {
            cmd.args(["--thinking", &cfg.thinking]);
        }
        if !cfg.session {
            cmd.arg("-no-session");
        }
        if cfg.max_turns > 0 {
            cmd.args(["-max-turns", &cfg.max_turns.to_string()]);
        }
        if cfg.max_tool_calls > 0 {
            cmd.args(["-max-tool-calls", &cfg.max_tool_calls.to_string()]);
        }
        if cfg.max_cost > 0.0 {
            cmd.args(["-max-cost", &cfg.max_cost.to_string()]);
        }
        if cfg.timeout_s > 0 {
            cmd.args(["-timeout", &format!("{}s", cfg.timeout_s)]);
        }
        // malachi 0.24+: a role, a tool list, no MCP servers.
        let role_file = if cfg.role.is_empty() {
            None
        } else {
            let path = std::env::temp_dir().join(format!("malachi-roc-{}-agent-{id}-role.md", std::process::id()));
            std::fs::write(&path, &cfg.role).map_err(|e| format!("writing the role to {}: {e}", path.display()))?;
            cmd.arg("-role").arg(&path);
            Some(path)
        };
        if !cfg.tools.is_empty() {
            cmd.args(["-tools", &cfg.tools.join(",")]);
        }
        if cfg.no_mcp {
            cmd.arg("-no-mcp");
        }
        cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true);
        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => {
                if let Some(p) = &role_file {
                    let _ = std::fs::remove_file(p);
                }
                return Err(format!("starting {}: {e}", cfg.malachi));
            }
        };

        let stdin = child.stdin.take().expect("piped stdin");
        let stdout = child.stdout.take().expect("piped stdout");
        let stderr = child.stderr.take().expect("piped stderr");
        let pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>> = Arc::default();

        // malachi's own diagnostics, labelled with the agent they came from.
        tokio::spawn(async move {
            let mut lines = BufReader::new(stderr).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                eprintln!("[agent {id}] {line}");
            }
        });

        let reader_pending = pending.clone();
        tokio::spawn(async move {
            let mut run = RunState::default();
            let mut lines = BufReader::new(stdout).lines();
            loop {
                match lines.next_line().await {
                    Ok(Some(line)) => {
                        let Ok(record) = serde_json::from_str::<Value>(&line) else {
                            eprintln!("[agent {id}] unreadable record: {}", truncate(&line, 200));
                            continue;
                        };
                        if record["type"] == "response" {
                            if let Some(rid) = record["id"].as_u64() {
                                if let Some(tx) = reader_pending.lock().unwrap().remove(&rid) {
                                    let _ = tx.send(record);
                                }
                            }
                            continue;
                        }
                        run.handle(hub, id, &handle, &record);
                    }
                    Ok(None) => break,
                    Err(e) => {
                        eprintln!("[agent {id}] reading malachi's output: {e}");
                        break;
                    }
                }
            }
            // The process is gone (or its output is). Fail anything waiting.
            reader_pending.lock().unwrap().clear();
            let why = "malachi's output ended".to_string();
            hub.update(&handle, |s| {
                if s.running {
                    s.running = false;
                    s.outcome = Some(Outcome::Failed(format!("the agent stopped mid-run: {why}")));
                }
                s.exited = Some(why.clone());
            });
            hub.emit(Event::now(id, "exited").detail(why));
        });

        let agent = RpcAgent {
            stdin: tokio::sync::Mutex::new(stdin),
            child: Mutex::new(Some(child)),
            pending,
            next_request: AtomicU64::new(1),
            role_file,
        };
        if cfg.plan_mode {
            if let Err(e) = agent.request(json!({ "type": "set_plan_mode", "enabled": true })).await {
                agent.kill();
                return Err(format!("turning on plan mode: {e}"));
            }
        }
        Ok(agent)
    }

    /// Send a command and wait for its response.
    async fn request(&self, mut command: Value) -> Result<Value, String> {
        let rid = self.next_request.fetch_add(1, Ordering::Relaxed);
        command["id"] = json!(rid);
        let (tx, rx) = oneshot::channel();
        self.pending.lock().unwrap().insert(rid, tx);
        let mut line = command.to_string();
        line.push('\n');
        {
            let mut stdin = self.stdin.lock().await;
            stdin.write_all(line.as_bytes()).await.map_err(|e| format!("writing to malachi: {e}"))?;
            stdin.flush().await.map_err(|e| format!("writing to malachi: {e}"))?;
        }
        let response = match tokio::time::timeout(RESPONSE_TIMEOUT, rx).await {
            Ok(Ok(r)) => r,
            Ok(Err(_)) => return Err("malachi exited before answering".into()),
            Err(_) => {
                self.pending.lock().unwrap().remove(&rid);
                return Err(format!("malachi didn't answer {} within {:?}", command["type"], RESPONSE_TIMEOUT));
            }
        };
        if response["success"] == true {
            Ok(response)
        } else {
            Err(response["error"].as_str().unwrap_or("malachi refused the command").to_string())
        }
    }

    /// Start a run; `answer` asks it for its result as data (malachi 0.24+).
    pub async fn prompt(&self, message: String, answer: Option<Value>) -> Result<(), String> {
        let mut command = json!({ "type": "prompt", "message": message });
        if let Some(answer) = answer {
            command["answer"] = answer;
        }
        self.request(command).await.map(|_| ())
    }

    pub async fn steer(&self, message: String) -> Result<(), String> {
        self.request(json!({ "type": "steer", "message": message })).await.map(|_| ())
    }

    pub async fn abort(&self) -> Result<(), String> {
        self.request(json!({ "type": "abort" })).await.map(|_| ())
    }

    pub fn kill(&self) {
        if let Some(mut child) = self.child.lock().unwrap().take() {
            let _ = child.start_kill();
        }
        if let Some(p) = &self.role_file {
            let _ = std::fs::remove_file(p);
        }
    }
}

impl Drop for RpcAgent {
    fn drop(&mut self) {
        if let Some(p) = &self.role_file {
            let _ = std::fs::remove_file(p);
        }
    }
}

/// What the reader remembers about the run in progress.
#[derive(Default)]
struct RunState {
    /// The latest assistant message's text, and its error if it failed.
    last_text: String,
    last_error: Option<String>,
}

impl RunState {
    fn handle(&mut self, hub: &Hub, id: u64, handle: &AgentHandle, record: &Value) {
        let emit = |kind: &str, name: &str, detail: String, is_error: bool| {
            hub.emit(Event::now(id, kind).name(name).detail(detail).error(is_error));
        };
        match record["type"].as_str().unwrap_or("") {
            "agent_start" => {
                self.last_text.clear();
                self.last_error = None;
                hub.update(handle, |s| s.usage = Usage { started: Some(Instant::now()), ..Usage::default() });
                emit("run_start", "", String::new(), false);
            }
            "tool_execution_start" => {
                let args = &record["args"];
                // The field that says what the call does (a command, a
                // script, a path) says more than the JSON around it.
                let detail = ["command", "code", "path", "pattern", "url", "query"]
                    .iter()
                    .find_map(|field| args[*field].as_str())
                    .map(str::to_string)
                    .unwrap_or_else(|| args.to_string());
                emit("tool_start", record["toolName"].as_str().unwrap_or(""), truncate(&detail, DETAIL_CHARS), false);
            }
            "tool_execution_end" => {
                let output = content_text(&record["result"]["content"]);
                emit(
                    "tool_end",
                    record["toolName"].as_str().unwrap_or(""),
                    truncate(output.trim_end(), DETAIL_CHARS),
                    record["isError"] == true,
                );
            }
            "message_end" if record["message"]["role"] == "assistant" => {
                let message = &record["message"];
                self.last_text = content_text(&message["content"]);
                self.last_error = match message["stopReason"].as_str() {
                    Some("error") => Some(message["errorMessage"].as_str().unwrap_or("the model call failed").to_string()),
                    Some("aborted") => Some("aborted".to_string()),
                    _ => None,
                };
                if !self.last_text.is_empty() {
                    emit("reply", "", self.last_text.clone(), false);
                }
                let usage = &message["usage"];
                let mut event = Event::now(id, "usage").name(message["model"].as_str().unwrap_or(""));
                event.tokens = usage["totalTokens"].as_u64().unwrap_or(0);
                event.cost = usage["cost"]["total"].as_f64().unwrap_or(0.0);
                hub.update(handle, |s| {
                    s.usage.turns += 1;
                    s.usage.tokens += event.tokens;
                    s.usage.cost += event.cost;
                    if let Some(model) = message["model"].as_str().filter(|m| !m.is_empty()) {
                        s.usage.model = model.to_string();
                    }
                });
                hub.emit(event);
            }
            // malachi 0.23+: the run hit a budget. It still settles (with
            // the reply the model gave on its last, tool-less turn).
            "run_limit_reached" => {
                emit("limit", record["limit"].as_str().unwrap_or(""), record["message"].as_str().unwrap_or("").to_string(), true);
            }
            // malachi 0.24+: how a run that asked for an answer ended, once,
            // before agent_settled.
            "answer" => {
                let result = match &record["answer"] {
                    Value::Null => Err(record["error"].as_str().unwrap_or("no answer").to_string()),
                    v => Ok(v.to_string()),
                };
                let (detail, is_error) = match &result {
                    Ok(json) => (json.clone(), false),
                    Err(why) => (why.clone(), true),
                };
                hub.update(handle, |s| s.answer = Some(result));
                emit("answer", record["tool"].as_str().unwrap_or(""), detail, is_error);
            }
            "agent_settled" => {
                let outcome = match self.last_error.take() {
                    Some(err) => Outcome::Failed(err),
                    None => Outcome::Settled(std::mem::take(&mut self.last_text)),
                };
                hub.update(handle, |s| {
                    s.running = false;
                    s.outcome = Some(outcome.clone());
                    s.usage.ended = Some(Instant::now());
                });
                match outcome {
                    Outcome::Settled(text) => emit("settled", "", text, false),
                    Outcome::Failed(err) => emit("failed", "", err, true),
                }
            }
            _ => {}
        }
    }
}

/// The text parts of a message's content (a string, or a list of parts).
fn content_text(content: &Value) -> String {
    match content {
        Value::String(s) => s.clone(),
        Value::Array(parts) => parts
            .iter()
            .filter(|p| p["type"] == "text")
            .filter_map(|p| p["text"].as_str())
            .collect::<Vec<_>>()
            .join(""),
        _ => String::new(),
    }
}

fn truncate(s: &str, chars: usize) -> String {
    match s.char_indices().nth(chars) {
        Some((at, _)) => format!("{}…", &s[..at]),
        None => s.to_string(),
    }
}

/// The models malachi can run, as (provider, model): the default provider's
/// live list, then the built-in models of every other provider with a key
/// (malachi's `get_available_models`). Asks a short-lived `malachi -mode rpc`
/// that runs no agent.
pub async fn available_models(malachi: &str) -> Result<Vec<(String, String)>, String> {
    let dir = std::env::temp_dir();
    let mut child = Command::new(malachi)
        .args(["-mode", "rpc", "-no-session", "-no-mcp", "-cwd"])
        .arg(&dir)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| format!("starting {malachi}: {e}"))?;
    let mut stdin = child.stdin.take().expect("piped stdin");
    let mut lines = BufReader::new(child.stdout.take().expect("piped stdout")).lines();
    stdin
        .write_all(b"{\"id\":1,\"type\":\"get_available_models\"}\n")
        .await
        .map_err(|e| format!("writing to malachi: {e}"))?;
    let read = async {
        while let Ok(Some(line)) = lines.next_line().await {
            let Ok(r) = serde_json::from_str::<Value>(&line) else { continue };
            if r["type"] == "response" && r["id"] == 1 {
                return Ok(r);
            }
        }
        Err("malachi exited before answering".to_string())
    };
    let response = tokio::time::timeout(RESPONSE_TIMEOUT, read)
        .await
        .map_err(|_| "malachi didn't list its models in time".to_string())??;
    let _ = child.start_kill();
    if response["success"] != true {
        return Err(response["error"].as_str().unwrap_or("malachi refused to list its models").to_string());
    }
    let mut out: Vec<(String, String)> = Vec::new();
    for m in response["data"]["models"].as_array().into_iter().flatten() {
        let (Some(p), Some(id)) = (m["provider"].as_str(), m["id"].as_str()) else { continue };
        if !out.iter().any(|(q, j)| q == p && j == id) {
            out.push((p.to_string(), id.to_string()));
        }
    }
    Ok(out)
}
