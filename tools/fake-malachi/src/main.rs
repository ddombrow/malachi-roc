//! A stand-in for `malachi` that plays scripted agents instead of asking a
//! model, so legion can be tested end to end in seconds and for free.
//!
//! It answers the two ways malachi-roc runs malachi:
//!
//! - `malachi -mode rpc ...`: an agent. It speaks the JSONL protocol
//!   (`src/rpc.rs`): `prompt`, `abort`, `steer`, `set_plan_mode` and
//!   `get_available_models` get a `response`; a prompt runs the role's next
//!   scripted step and emits the events malachi would (`agent_start`, tool
//!   calls, `message_end` with usage, `answer`, `agent_settled`).
//! - `malachi -exec -cwd DIR [-timeout Ns] ... -- PROGRAM ARGS`: a command,
//!   run as is (no sandbox), exiting 124 past its timeout as malachi does.
//!
//! The script is a JSON file named by `$FAKE_MALACHI_SCRIPT`: steps per role,
//! taken one per prompt, in order.
//!
//! ```json
//! { "builder": [ { "write": { "greet.sh": "echo hi\n" }, "reply": "Done.\nCommit: Greet" } ] }
//! ```
//!
//! A step's actions, in this order: `run` (a bash command in the agent's
//! directory), `delete` (paths), `write` (path to content), then `limit` (a
//! `run_limit_reached` with this message), and the run ends with `fail` (a
//! failed model call with this message), or `reply` (its text; default
//! "Done.") and `answer` (any JSON). The role is read from the role prompt
//! (`-role FILE`): legion's prompts begin "You are the scout", "You are a
//! builder agent", and so on.
//!
//! Every prompt is logged, one JSON line each, to `calls.jsonl` beside the
//! script (`{"role", "call", "cwd", "task", "plan_mode", "args"}`), and the
//! count of each role's calls kept in `<script>.calls/`, so tests can check
//! what legion asked.

use std::collections::HashMap;
use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.iter().any(|a| a == "-exec") {
        return exec(&args);
    }
    if args.iter().any(|a| a == "-version" || a == "--version") {
        println!("malachi v0.0.0-fake");
        return ExitCode::SUCCESS;
    }
    match flag(&args, "-mode").as_deref() {
        Some("rpc") => rpc(&args),
        _ => {
            eprintln!("fake-malachi: only -mode rpc and -exec are faked; got {args:?}");
            ExitCode::from(2)
        }
    }
}

/// The value after `name` (`-cwd DIR`), if any.
fn flag(args: &[String], name: &str) -> Option<String> {
    args.iter().position(|a| a == name).and_then(|i| args.get(i + 1)).cloned()
}

// ---- -exec ----------------------------------------------------------------

/// Run the command after `--` in `-cwd`, unconfined, with `-timeout`.
fn exec(args: &[String]) -> ExitCode {
    let Some(dash) = args.iter().position(|a| a == "--") else {
        eprintln!("fake-malachi -exec: no -- before the command");
        return ExitCode::from(125);
    };
    let (opts, command) = (&args[..dash], &args[dash + 1..]);
    let Some((program, rest)) = command.split_first() else {
        eprintln!("fake-malachi -exec: no command");
        return ExitCode::from(125);
    };
    let timeout = flag(opts, "-timeout")
        .and_then(|t| t.trim_end_matches('s').parse::<u64>().ok())
        .map(Duration::from_secs);
    let mut cmd = Command::new(program);
    cmd.args(rest);
    if let Some(cwd) = flag(opts, "-cwd") {
        cmd.current_dir(cwd);
    }
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("fake-malachi -exec: starting {program}: {e}");
            return ExitCode::from(125);
        }
    };
    let started = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return ExitCode::from(status.code().unwrap_or(1).clamp(0, 255) as u8),
            Ok(None) if timeout.is_some_and(|t| started.elapsed() > t) => {
                let _ = child.kill();
                let _ = child.wait();
                return ExitCode::from(124);
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(20)),
            Err(e) => {
                eprintln!("fake-malachi -exec: waiting for {program}: {e}");
                return ExitCode::from(125);
            }
        }
    }
}

// ---- -mode rpc ------------------------------------------------------------

/// Where the script and its bookkeeping live.
struct Script {
    path: PathBuf,
}

impl Script {
    fn from_env() -> Result<Script, String> {
        let path = std::env::var("FAKE_MALACHI_SCRIPT").map_err(|_| "FAKE_MALACHI_SCRIPT is not set".to_string())?;
        Ok(Script { path: PathBuf::from(path) })
    }

    /// The role's next step (and which call this is, from 1), counting it.
    fn next(&self, role: &str) -> Result<(Value, u64), String> {
        let text = std::fs::read_to_string(&self.path).map_err(|e| format!("reading {}: {e}", self.path.display()))?;
        let script: Value = serde_json::from_str(&text).map_err(|e| format!("{}: {e}", self.path.display()))?;
        let counts = self.path.with_extension("calls");
        std::fs::create_dir_all(&counts).map_err(|e| e.to_string())?;
        let counter = counts.join(role);
        let done: u64 = std::fs::read_to_string(&counter).ok().and_then(|n| n.trim().parse().ok()).unwrap_or(0);
        std::fs::write(&counter, (done + 1).to_string()).map_err(|e| e.to_string())?;
        let step = script[role].get(done as usize).cloned().ok_or_else(|| {
            format!("fake-malachi: the script has no step {} for the {role}", done + 1)
        })?;
        Ok((step, done + 1))
    }

    fn log(&self, entry: Value) {
        let path = self.path.with_file_name("calls.jsonl");
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(f, "{entry}");
        }
    }
}

/// Which of legion's roles a role prompt is, by how it begins.
fn role_of(prompt: &str) -> String {
    const ROLES: &[(&str, &str)] = &[
        ("You are the scout", "scout"),
        ("You are the specification agent", "spec"),
        ("You are the check writer", "checker"),
        ("You are a builder agent", "builder"),
        ("You are the verification agent", "verifier"),
        ("You are the final reviewer", "reviewer"),
        ("You are a performance engineer", "chaser"),
        ("You are the checklist writer", "drafter"),
        ("You are a worker", "worker"),
        ("You are the judge", "judge"),
    ];
    let head = prompt.trim_start();
    ROLES
        .iter()
        .find(|(start, _)| head.starts_with(start))
        .map(|(_, role)| role.to_string())
        .unwrap_or_else(|| "agent".to_string())
}

#[derive(Clone)]
struct Out(Arc<Mutex<std::io::Stdout>>);

impl Out {
    fn send(&self, record: Value) {
        let mut out = self.0.lock().unwrap();
        let _ = writeln!(out, "{record}");
        let _ = out.flush();
    }
}

fn rpc(args: &[String]) -> ExitCode {
    let out = Out(Arc::new(Mutex::new(std::io::stdout())));
    let cwd = flag(args, "-cwd").unwrap_or_else(|| ".".into());
    let role = flag(args, "-role")
        .and_then(|p| std::fs::read_to_string(p).ok())
        .map(|text| role_of(&text))
        .unwrap_or_else(|| "agent".into());
    let mut plan_mode = false;
    let aborted = Arc::new(AtomicBool::new(false));
    let mut run: Option<std::thread::JoinHandle<()>> = None;

    for line in std::io::stdin().lock().lines() {
        let Ok(line) = line else { break };
        let Ok(cmd) = serde_json::from_str::<Value>(&line) else { continue };
        let id = cmd["id"].clone();
        let kind = cmd["type"].as_str().unwrap_or("").to_string();
        let respond = |data: Value| out.send(json!({ "type": "response", "command": kind, "success": true, "id": id, "data": data }));
        match kind.as_str() {
            "get_available_models" => respond(json!({ "models": [
                { "provider": "fake", "id": "model" },
                { "provider": "fake", "id": "other-model" },
            ] })),
            "set_plan_mode" => {
                plan_mode = cmd["enabled"] == true;
                respond(Value::Null);
            }
            "steer" => respond(Value::Null),
            "abort" => {
                aborted.store(true, Ordering::SeqCst);
                respond(Value::Null);
            }
            "prompt" => {
                respond(Value::Null);
                let task = cmd["message"].as_str().unwrap_or("").to_string();
                let wants_answer = !cmd["answer"].is_null();
                let (out, cwd, role, aborted) = (out.clone(), cwd.clone(), role.clone(), aborted.clone());
                let args = args.to_vec();
                if let Some(previous) = run.take() {
                    let _ = previous.join();
                }
                run = Some(std::thread::spawn(move || {
                    play(&out, &cwd, &role, &task, wants_answer, plan_mode, &args, &aborted);
                }));
            }
            _ => out.send(json!({ "type": "response", "command": kind, "success": false, "id": id, "error": format!("fake-malachi does not fake {kind}") })),
        }
    }
    if let Some(r) = run.take() {
        let _ = r.join();
    }
    ExitCode::SUCCESS
}

/// Run a command to its end, or until the run is aborted.
fn until_aborted(cmd: &mut Command, aborted: &AtomicBool) -> std::io::Result<std::process::Output> {
    let mut child = cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;
    while child.try_wait()?.is_none() {
        if aborted.load(Ordering::SeqCst) {
            child.kill()?;
            let status = child.wait()?;
            return Ok(std::process::Output { status, stdout: vec![], stderr: vec![] });
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    child.wait_with_output()
}

/// One run: the role's next step, as the events malachi would send.
#[allow(clippy::too_many_arguments)]
fn play(out: &Out, cwd: &str, role: &str, task: &str, wants_answer: bool, plan_mode: bool, args: &[String], aborted: &AtomicBool) {
    out.send(json!({ "type": "agent_start" }));
    let settle = |text: &str, error: Option<&str>, answer: Option<Value>| {
        let mut message = json!({
            "role": "assistant",
            "content": [{ "type": "text", "text": text }],
            "model": "fake/model",
            "stopReason": "stop",
            "usage": { "totalTokens": 100, "cost": { "total": 0.001 } },
        });
        if let Some(e) = error {
            message["stopReason"] = json!(if e == "aborted" { "aborted" } else { "error" });
            message["errorMessage"] = json!(e);
        }
        out.send(json!({ "type": "message_end", "message": message }));
        if wants_answer {
            match answer {
                Some(a) => out.send(json!({ "type": "answer", "tool": "answer", "answer": a })),
                None => out.send(json!({ "type": "answer", "answer": null, "error": "the agent gave no answer" })),
            }
        }
        out.send(json!({ "type": "agent_settled" }));
    };

    let script = match Script::from_env() {
        Ok(s) => s,
        Err(e) => return settle("", Some(&e), None),
    };
    let (step, call) = match script.next(role) {
        Ok(s) => s,
        Err(e) => {
            script.log(json!({ "role": role, "call": 0, "cwd": cwd, "task": task, "plan_mode": plan_mode, "args": args, "error": e }));
            return settle("", Some(&e), None);
        }
    };
    script.log(json!({ "role": role, "call": call, "cwd": cwd, "task": task, "plan_mode": plan_mode, "args": args }));

    let tool = |name: &str, detail: Value, output: String, is_error: bool| {
        out.send(json!({ "type": "tool_execution_start", "toolName": name, "args": detail }));
        out.send(json!({
            "type": "tool_execution_end",
            "toolName": name,
            "result": { "content": [{ "type": "text", "text": output }] },
            "isError": is_error,
        }));
    };
    let dir = Path::new(cwd);

    if let Some(command) = step["run"].as_str() {
        let result = until_aborted(Command::new("bash").arg("-c").arg(command).current_dir(dir), aborted);
        let (text, ok) = match result {
            Ok(o) => (format!("{}{}", String::from_utf8_lossy(&o.stdout), String::from_utf8_lossy(&o.stderr)), o.status.success()),
            Err(e) => (e.to_string(), false),
        };
        tool("bash", json!({ "command": command }), text, !ok);
    }
    for path in step["delete"].as_array().into_iter().flatten().filter_map(Value::as_str) {
        let full = dir.join(path);
        let result = if full.is_dir() { std::fs::remove_dir_all(&full) } else { std::fs::remove_file(&full) };
        tool("bash", json!({ "command": format!("rm {path}") }), result.err().map(|e| e.to_string()).unwrap_or_default(), false);
    }
    let writes: HashMap<String, String> = step["write"]
        .as_object()
        .map(|m| m.iter().map(|(k, v)| (k.clone(), v.as_str().unwrap_or("").to_string())).collect())
        .unwrap_or_default();
    let mut paths: Vec<&String> = writes.keys().collect();
    paths.sort();
    for path in paths {
        let full = dir.join(path);
        if let Some(parent) = full.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let result = std::fs::write(&full, &writes[path]);
        tool("write", json!({ "path": path }), result.as_ref().err().map(|e| e.to_string()).unwrap_or_else(|| "written".into()), result.is_err());
    }
    if let Some(message) = step["limit"].as_str() {
        out.send(json!({ "type": "run_limit_reached", "limit": "turns", "message": message }));
    }
    if aborted.load(Ordering::SeqCst) {
        return settle("", Some("aborted"), None);
    }
    if let Some(error) = step["fail"].as_str() {
        return settle("", Some(error), None);
    }
    let reply = step["reply"].as_str().unwrap_or("Done.");
    let answer = step.get("answer").cloned();
    settle(reply, None, answer);
}
